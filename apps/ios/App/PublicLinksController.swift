import Combine
import Foundation
import RaiunCore
import UIKit
import UniformTypeIdentifiers

/// UI operations stay scoped to the captured item. Tests can exercise the state
/// machine with isolated services; the app constructs only real account services.
@MainActor
struct PublicLinkServices {
  let current: () -> Bool
  let create: (PublicLinkDraft) async throws -> PublicLinkAcknowledgement
  let retrieve: (String) async throws -> TransientPublicLink
  let revoke: (String) async throws -> PublicLinkAcknowledgement
  let refresh: () async -> ItemSharingInspection?
  let copy: (TransientPublicLink) -> Void
}

struct PublicLinkCopyFeedback: Equatable {
  let shareID: Data
  static var message: String {
    String(localized: "Link copied on this device. The clipboard copy expires in five minutes.")
  }
  static var verificationFailed: String {
    String(localized: "The link could not be verified. Refresh sharing and try again.")
  }

  func matches(_ id: String) -> Bool { shareID == Data(id.utf8) }
}

@MainActor
func copyPublicLinkOnThisDevice(_ link: TransientPublicLink) {
  UIPasteboard.general.setItems(
    [[UTType.url.identifier: link.urlForUserAction()]],
    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
}

@MainActor
final class PublicLinksController: ObservableObject {
  @Published private(set) var busy = false
  @Published private(set) var needsRefresh = false
  @Published private(set) var notice: String?
  @Published private(set) var copyFeedback: PublicLinkCopyFeedback?
  private var task: Task<Void, Never>?
  private var epoch = UUID()
  private var mutationActive = false
  private enum ExpectedChange {
    case created(String)
    case revoked(String)
  }
  private var expected: ExpectedChange?

  func create(_ draft: PublicLinkDraft, using services: PublicLinkServices) {
    mutate(
      using: services,
      operation: {
        let acknowledgement = try await services.create(draft)
        return .created(acknowledgement.shareID)
      })
  }

  func revoke(_ shareID: String, using services: PublicLinkServices) {
    mutate(
      using: services,
      operation: {
        let acknowledgement = try await services.revoke(shareID)
        return .revoked(acknowledgement.shareID)
      })
  }

  func copy(_ shareID: String, using services: PublicLinkServices) {
    guard begin(services, mutation: false) else { return }
    let ticket = epoch
    task = Task {
      defer { finish() }
      do {
        let link = try await services.retrieve(shareID)
        try Task.checkCancellation()
        guard ticket == epoch, services.current() else { return }
        // No suspension between final account admission and the explicit copy.
        services.copy(link)
        copyFeedback = PublicLinkCopyFeedback(shareID: Data(shareID.utf8))
        notice = PublicLinkCopyFeedback.message
      } catch {
        guard ticket == epoch, services.current(), !Task.isCancelled else { return }
        notice = PublicLinkCopyFeedback.verificationFailed
        needsRefresh = true
      }
    }
  }

  func observedRefresh(_ inspection: ItemSharingInspection) {
    clearCopyFeedback()
    guard !busy else { return }
    reconcile(inspection)
  }

  func cancel() {
    clearCopyFeedback()
    guard busy else { return }
    task?.cancel()
    if mutationActive {
      needsRefresh = true
      notice =
        "The operation was cancelled. Refresh sharing before trying again; the server may have changed the link."
    }
  }

  func invalidate() {
    epoch = UUID()
    task?.cancel()
    expected = nil
    copyFeedback = nil
    notice = nil
    needsRefresh = true
  }

  func clearCopyFeedback() {
    guard copyFeedback != nil else { return }
    copyFeedback = nil
    notice = nil
  }

  static func canManage(_ row: ItemShareRow, item: CloudItem) -> Bool {
    guard row.kind == .publicLink, row.association == .inspectedResource,
      row.isFolder == item.isFolder, case .recognizedBits(let mask) = row.permissions
    else { return false }
    return (item.isFolder ? [1, 4, 5, 15] : [1, 3]).contains(mask)
  }

  private func begin(_ services: PublicLinkServices, mutation: Bool) -> Bool {
    guard !busy, !needsRefresh, services.current(), !Task.isCancelled else { return false }
    clearCopyFeedback()
    busy = true
    mutationActive = mutation
    notice = nil
    return true
  }

  private func mutate(
    using services: PublicLinkServices,
    operation: @escaping @MainActor () async throws -> ExpectedChange
  ) {
    guard begin(services, mutation: true) else { return }
    let ticket = epoch
    task = Task {
      defer { finish() }
      do {
        let change = try await operation()
        guard ticket == epoch, services.current(), !Task.isCancelled else { return }
        expected = change
        needsRefresh = true
        switch change {
        case .created: notice = "The server acknowledged link creation. Checking sharing…"
        case .revoked: notice = "The server acknowledged link revocation. Checking sharing…"
        }
        if let inspection = await services.refresh(), ticket == epoch,
          services.current(), !Task.isCancelled
        {
          reconcile(inspection)
        } else if ticket == epoch, services.current(), !Task.isCancelled {
          notice =
            "The server acknowledged the change, but sharing could not be refreshed. Refresh before another action."
        }
      } catch {
        guard ticket == epoch, services.current(), !Task.isCancelled else { return }
        needsRefresh = true
        if let error = error as? PublicLinkError, error != .outcomeUncertain {
          notice = error.localizedDescription
        } else {
          notice = "The link may have changed on the server. Refresh sharing before trying again."
        }
      }
    }
  }

  private func reconcile(_ inspection: ItemSharingInspection) {
    guard let expected else {
      needsRefresh = false
      notice = nil
      return
    }
    let verified: Bool
    switch expected {
    case .created(let id):
      verified = inspection.rows.contains {
        $0.id.utf8.elementsEqual(id.utf8) && Self.canManage($0, item: inspection.item)
      }
      if verified { notice = "Link created. Use Copy link when you are ready to share it." }
    case .revoked(let id):
      verified = !inspection.rows.contains { $0.id.utf8.elementsEqual(id.utf8) }
      if verified {
        notice = "Link revoked. Other shares and Space membership can still grant access."
      }
    }
    needsRefresh = !verified
    if verified {
      self.expected = nil
    } else {
      notice =
        "The server acknowledged the change, but the list has not confirmed it. Refresh sharing before another action."
    }
  }

  private func finish() {
    task = nil
    busy = false
    mutationActive = false
  }
}

extension AppStore {
  func publicLinkServices(
    context: ItemSharingContext, refresh: @escaping @MainActor () async -> ItemSharingInspection?
  ) -> PublicLinkServices {
    PublicLinkServices(
      current: { self.sharingContextIsCurrent(context) },
      create: { try await self.createPublicLink($0, context: context) },
      retrieve: { try await self.retrievePublicLink(shareID: $0, context: context) },
      revoke: { try await self.revokePublicLink(shareID: $0, context: context) },
      refresh: refresh,
      copy: { link in
        guard self.sharingContextIsCurrent(context) else { return }
        copyPublicLinkOnThisDevice(link)
      })
  }
}
