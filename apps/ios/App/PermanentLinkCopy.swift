import Foundation
import RaiunCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The action never grants access or infers a URL from an item ID.
struct PermanentLinkCopy: Identifiable, Sendable {
  let id = UUID()
  private let target: FileActionsTarget
  private let folder: URL
  private let scene: AppLockSceneState.ID
  private let revision: UUID
  private let admission: AppLockController.Admission

  static func supports(_ item: CloudItem, space: CloudSpace?) -> Bool {
    guard let space, space.isPersonal == true || space.isProject == true,
      !item.isEncryptedBoundary, !item.id.isEmpty,
      !item.name.lowercased().hasSuffix(".vault"),
      !item.url.pathComponents.contains(where: { $0.lowercased().hasSuffix(".vault") })
    else { return false }
    return item.isFolder || FileVersionsContext.ordinaryVersion(item)
  }

  @MainActor
  init?(item: CloudItem, scene: AppLockSceneState.ID?, store: AppStore) {
    guard let session = store.searchContext(), let space = store.selectedSpace,
      let folder = store.folder, Self.supports(item, space: space),
      let scene, let revision = store.appLock.ownerSceneRevision(scene),
      let admission = try? store.appLock.captureAdmission()
    else { return nil }
    target = FileActionsTarget(session: session, space: space, folder: folder, item: item)
    self.folder = folder
    self.scene = scene
    self.revision = revision
    self.admission = admission
    guard isCurrent(in: store) else { return nil }
  }

  @MainActor
  func isCurrent(in store: AppStore) -> Bool {
    !store.isUITest && store.contentIsReady && !store.recoveryRequired && !store.recoveryInProgress
      && store.folderSignInFailure == nil && store.appLock.accepts(admission)
      && store.appLock.ownerSceneRevision(scene) == revision && target.isCurrent(in: store)
  }

  @MainActor
  func canShare(in store: AppStore) -> Bool {
    store.ordinaryFileCopyAvailable && isCurrent(in: store)
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
  }

  @MainActor
  func retrieve(in store: AppStore, active: @MainActor () -> Bool) async throws -> PermanentFileLink
  {
    let saved = target.session.account
    let client = PermanentFileLinkClient(account: store.makeClient(saved).account)
    let check: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard isCurrent(in: store) else { throw CancellationError() }
    }
    try check()
    guard active() else { throw CancellationError() }
    let credential = try await store.credential(saved)
    try check()
    guard active() else { throw CancellationError() }
    let link = try await store.network {
      try await client.retrieve(
        for: target.item, parent: folder, in: target.space, credential: credential,
        requireCurrent: { try await check() })
    }
    try check()
    guard active() else { throw CancellationError() }
    return link
  }
}

struct PermanentLinkConfirmation: ViewModifier {
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var phase
  @Binding var pending: PermanentLinkCopy?
  @State private var confirmed: PermanentLinkCopy?
  @State private var shareID: UUID?
  let blocked: Bool
  let presenter: BrowserFileCopyShare

  func body(content: Content) -> some View {
    content
      .alert(
        "Permanent link",
        isPresented: Binding(
          get: { pending != nil }, set: { if !$0 { pending = nil } }),
        presenting: pending
      ) { request in
        Button("Cancel", role: .cancel) {}
        if request.canShare(in: store) {
          Button("Share link") {
            guard phase == .active, !blocked, request.canShare(in: store) else { return }
            shareID = request.id
            confirmed = request
          }
        }
        Button("Copy permanent link") {
          guard phase == .active, !blocked, request.isCurrent(in: store) else { return }
          shareID = nil
          confirmed = request
        }
      } message: { _ in
        Text(
          "Open this item on another device after signing in. The link contains the server address and item ID. If you share it, the app you choose can see both. The link gives no new permissions and does not include unsaved edits."
        )
      }
      .task(id: confirmed?.id) {
        guard let request = confirmed else { return }
        defer { if confirmed?.id == request.id { confirmed = nil } }
        do {
          let share = shareID == request.id
          let link = try await request.retrieve(in: store) {
            phase == .active && !blocked && confirmed?.id == request.id
              && (!share || request.canShare(in: store))
          }
          try Task.checkCancellation()
          guard phase == .active, !blocked, confirmed?.id == request.id,
            request.isCurrent(in: store)
          else { return }
          if share {
            try presenter.shareLink(link, access: request, in: store)
            return
          }
          UIPasteboard.general.setItems(
            [[UTType.url.identifier: link.urlForUserAction()]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
          store.message = String(
            localized: "Link copied on this device. The clipboard copy expires in five minutes.")
        } catch is CancellationError {
          return
        } catch {
          if !Task.isCancelled, request.isCurrent(in: store), confirmed?.id == request.id {
            store.message = String(
              localized: "Could not verify the permanent link. Refresh the folder and try again.")
          }
        }
      }
      .onChange(of: phase) { _, new in if new != .active { clear() } }
      .onChange(of: blocked) { _, new in if new { clear() } }
      .onChange(of: store.contextGeneration) { _, _ in clear() }
      .onChange(of: store.items) { _, _ in clear() }
      .onChange(of: pending?.id) { _, new in if new != nil { confirmed = nil } }
      .onDisappear { clear() }
  }

  private func clear() {
    pending = nil
    confirmed = nil
    shareID = nil
  }
}
