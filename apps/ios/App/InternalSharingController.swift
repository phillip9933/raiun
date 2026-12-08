import Combine
import Foundation
import RaiunCore

/// Services own account-operation registration and recheck admission after
/// credentials. canBegin excludes competing work; current stays true for the
/// operation that already owns busy.
@MainActor
struct InternalSharingServices {
  let current: () -> Bool
  let canBegin: () -> Bool
  let search: (String) async throws -> RecipientSearchPage
  let create:
    (ShareRecipient, Int, RecipientSearchContext) async throws
      -> InternalShareAcknowledgement
  let update: (ItemShareRow, Int) async throws -> InternalShareAcknowledgement
  let revoke: (ItemShareRow) async throws -> InternalShareAcknowledgement
  let refresh: () async -> ItemSharingInspection?
}

/// Recipient results, selection and acknowledgements live only in this captured
/// item session. Acknowledgements never optimistically alter the sharing list.
@MainActor
final class InternalSharingController: ObservableObject {
  @Published private(set) var query = ""
  @Published private(set) var page: RecipientSearchPage?
  @Published private(set) var selection: ShareRecipient?
  @Published private(set) var busy = false
  @Published private(set) var needsRefresh = false
  @Published private(set) var notice: String?
  private let context: ItemSharingContext
  private var task: Task<Void, Never>?
  private var epoch = UUID()
  private var queryEpoch = UUID()
  private var invalidated = false
  private var mutationActive = false

  private enum ExpectedChange {
    case created(String, ShareRecipient, permissions: Int)
    case updated(ItemShareRow, permissions: Int)
    case revoked(String)
  }
  private var expected: ExpectedChange?

  init(context: ItemSharingContext) { self.context = context }

  func setQuery(_ value: String) {
    guard !equal(value, query) else { return }
    query = value
    queryEpoch = UUID()
    page = nil
    selection = nil
    if busy && !mutationActive { task?.cancel() }
  }

  func search(using services: InternalSharingServices) {
    guard begin(services, mutation: false) else { return }
    let ticket = epoch
    let queryTicket = queryEpoch
    let requested = query
    page = nil
    selection = nil
    task = Task {
      defer { finish() }
      guard current(ticket, services) else { return }
      do {
        let result = try await services.search(requested)
        guard current(ticket, services), queryTicket == queryEpoch,
          equal(result.context.query, requested.trimmingCharacters(in: .whitespacesAndNewlines)),
          matches(result.context)
        else { return }
        page = result
        notice = "First page of recipients. Refine your search for other matches."
      } catch {
        guard current(ticket, services), queryTicket == queryEpoch else { return }
        notice =
          (error as? RecipientSearchError)?.localizedDescription
          ?? (error as? AccountSharingError)?.localizedDescription
          ?? "Recipients could not be checked. Try searching again."
      }
    }
  }

  func select(_ recipient: ShareRecipient) {
    guard !invalidated, !busy, !needsRefresh, let page,
      matches(page.context), recipient.context.id == page.context.id,
      let verified = page.recipients.first(where: {
        $0.key == recipient.key && $0.context.id == page.context.id
      })
    else { return }
    // Retain the actual verified page member, never reconstruct a recipient.
    selection = verified
  }

  func create(permissions: Int, using services: InternalSharingServices) {
    guard
      InternalSharesClient.allowsCreatePermissions(permissions, forFolder: context.item.isFolder),
      let selection, let page, matches(page.context),
      selection.context.id == page.context.id,
      page.recipients.contains(where: { $0.key == selection.key })
    else { return }
    mutate(using: services) {
      let acknowledgement = try await services.create(selection, permissions, page.context)
      return .created(acknowledgement.shareID, selection, permissions: permissions)
    }
  }

  func revoke(_ row: ItemShareRow, using services: InternalSharingServices) {
    guard Self.canRevoke(row, item: context.item) else { return }
    mutate(using: services) {
      let acknowledgement = try await services.revoke(row)
      guard self.equal(acknowledgement.shareID, row.id) else {
        throw InternalShareError.outcomeUncertain
      }
      return .revoked(row.id)
    }
  }

  func update(_ row: ItemShareRow, permissions: Int, using services: InternalSharingServices) {
    guard InternalSharesClient.canUpdatePermissions(row, for: context.item),
      case .recognizedBits(let old) = row.permissions, permissions != old,
      InternalSharesClient.allowsCreatePermissions(permissions, forFolder: context.item.isFolder)
    else { return }
    mutate(using: services) {
      let acknowledgement = try await services.update(row, permissions)
      guard self.equal(acknowledgement.shareID, row.id) else {
        throw InternalShareError.outcomeUncertain
      }
      return .updated(row, permissions: permissions)
    }
  }

  func observedRefresh(_ inspection: ItemSharingInspection) {
    guard !invalidated, !busy else { return }
    reconcile(inspection)
  }

  func cancel() {
    query = ""
    queryEpoch = UUID()
    page = nil
    selection = nil
    guard busy else { return }
    task?.cancel()
    if mutationActive {
      needsRefresh = true
      notice =
        "The operation was cancelled. Sharing may have changed. Refresh before another action."
    }
  }

  func invalidate() {
    invalidated = true
    epoch = UUID()
    queryEpoch = UUID()
    task?.cancel()
    query = ""
    page = nil
    selection = nil
    expected = nil
    notice = nil
    needsRefresh = true
  }

  func drain() async { await task?.value }

  static func canRevoke(_ row: ItemShareRow, item: CloudItem) -> Bool {
    InternalSharesClient.canRevoke(row, for: item)
  }

  private func begin(_ services: InternalSharingServices, mutation: Bool) -> Bool {
    guard !invalidated, !busy, !needsRefresh, !Task.isCancelled,
      services.current(), services.canBegin()
    else { return false }
    busy = true
    mutationActive = mutation
    notice = nil
    return true
  }

  private func current(_ ticket: UUID, _ services: InternalSharingServices) -> Bool {
    !invalidated && ticket == epoch && !Task.isCancelled && services.current()
  }

  private func mutate(
    using services: InternalSharingServices,
    operation: @escaping @MainActor () async throws -> ExpectedChange
  ) {
    guard begin(services, mutation: true) else { return }
    let ticket = epoch
    needsRefresh = true
    page = nil
    selection = nil
    task = Task {
      defer { finish() }
      guard current(ticket, services) else { return }
      do {
        let change = try await operation()
        guard current(ticket, services) else { return }
        expected = change
        notice = "The server acknowledged the change. Checking sharing…"
        if let inspection = await services.refresh(), current(ticket, services) {
          reconcile(inspection)
        } else if current(ticket, services) {
          notice =
            "The server acknowledged the change, but sharing could not be refreshed. Refresh before another action."
        }
      } catch {
        guard current(ticket, services) else { return }
        if let known = error as? InternalShareError, known != .outcomeUncertain {
          notice = known.localizedDescription
        } else {
          notice = "Sharing may have changed on the server. Refresh before another action."
        }
      }
    }
  }

  private func reconcile(_ inspection: ItemSharingInspection) {
    guard matches(inspection), inspection.capabilities.sharingEnabled else {
      needsRefresh = true
      notice = "Sharing details could not be verified for this item. Refresh before another action."
      return
    }
    guard let expected else {
      needsRefresh = false
      notice = nil
      return
    }
    let verified: Bool
    switch expected {
    case .created(let id, let recipient, let permissions):
      verified =
        refreshedGrant(
          in: inspection, id: id, recipientID: recipient.id,
          kind: recipient.kind == .user ? .user : .group, permissions: permissions) != nil
      if verified {
        notice = "Sharing creation confirmed. Other server rules can still affect access."
      }
    case .updated(let row, let permissions):
      let matching = refreshedGrant(
        in: inspection, id: row.id, recipientID: row.recipientID,
        kind: row.kind, permissions: permissions)
      verified =
        matching.map {
          InternalSharesClient.canUpdatePermissions($0, for: context.item)
        } == true
      if verified {
        notice = String(localized: "Share permissions updated.")
      }
    case .revoked(let id):
      verified = !inspection.rows.contains { equal($0.id, id) }
      if verified {
        notice = "Share revoked. Other shares and Space membership can still grant access."
      }
    }
    needsRefresh = !verified
    if verified {
      self.expected = nil
    } else {
      notice =
        "The server acknowledged the change, but the list has not confirmed it. Refresh before another action."
    }
  }

  private func refreshedGrant(
    in inspection: ItemSharingInspection, id: String, recipientID: String?,
    kind: ItemShareKind, permissions: Int
  ) -> ItemShareRow? {
    let rows = inspection.rows.filter { equal($0.id, id) }
    guard let recipientID, rows.count == 1, let row = rows.first, row.kind == kind,
      row.association == .inspectedResource, row.isFolder == context.item.isFolder,
      row.resourceID.map({ equal($0, context.item.id) }) == true,
      row.recipientID.map({ equal($0, recipientID) }) == true,
      row.permissions == .recognizedBits(permissions)
    else { return nil }
    return row
  }

  private func matches(_ result: RecipientSearchContext) -> Bool {
    equal(result.accountID, context.session.account.id)
      && equal(result.server.absoluteString, context.session.account.server.absoluteString)
      && equal(result.resourceID, context.item.id)
      && equal(result.itemURL.absoluteString, context.item.url.absoluteString)
      && result.isFolder == context.item.isFolder && sameSpace(result.space)
      && !context.item.isEncryptedBoundary
  }

  private func matches(_ result: ItemSharingInspection) -> Bool {
    equal(result.accountID, context.session.account.id)
      && equal(result.server.absoluteString, context.session.account.server.absoluteString)
      && equal(result.item.id, context.item.id)
      && equal(result.item.url.absoluteString, context.item.url.absoluteString)
      && result.item.isFolder == context.item.isFolder && !result.item.isEncryptedBoundary
      && !context.item.isEncryptedBoundary && sameSpace(result.space)
  }

  private func sameSpace(_ space: CloudSpace) -> Bool {
    equal(space.id, context.space.id) && equal(space.rootItemID, context.space.rootItemID)
      && equal(space.davRoot.absoluteString, context.space.davRoot.absoluteString)
  }

  private func equal(_ left: String, _ right: String) -> Bool {
    left.utf8.elementsEqual(right.utf8)
  }

  private func finish() {
    task = nil
    busy = false
    mutationActive = false
  }
}
