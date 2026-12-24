import Foundation
import RaiunCore

/// The saved copy contains ciphertext only. Its captured Personal root is a
/// local draft origin. Publication still requires live destination checks.
struct SavedDraftHandoff: Identifiable, Sendable {
  let id = UUID()
  let access: NewTextDraftAccess
  let record: OfflineRecord
  let origin: NewTextDraftOrigin

  static func origin(
    for item: CloudItem, in space: CloudSpace, account: SavedAccount
  ) -> NewTextDraftOrigin? {
    guard DraftHandoffSelection.accepts(item, in: space, folder: space.davRoot) else { return nil }
    return try? NewTextDraftOrigin(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName),
      space: space, folderID: space.rootItemID, folderURL: space.davRoot, folderName: space.name)
  }

  @MainActor
  static func origin(for record: OfflineRecord, in store: AppStore) -> NewTextDraftOrigin? {
    guard let account = store.selectedAccount, record.accountID.utf8.elementsEqual(account.id.utf8)
    else { return nil }
    if case .failed(_, needsSignIn: true) = store.spaceDiscovery { return nil }

    let personal: CloudSpace
    if let current = store.draftHandoffPersonal {
      // Legacy downloads need a verified Personal root from this session.
      personal = current
    } else {
      // A disconnected launch may have no discovery yet. A completed listing
      // without exactly one Personal root must never fall back to the snapshot.
      if case .loaded = store.spaceDiscovery { return nil }
      guard store.spaces.isEmpty, let recorded = record.draftHandoffOrigin else { return nil }
      personal = CloudSpace(
        id: recorded.spaceID, name: recorded.spaceName, davRoot: recorded.rootURL,
        rootItemID: recorded.rootID, isPersonal: true)
    }
    guard personal.id.utf8.elementsEqual(record.spaceID.utf8),
      let origin = origin(for: record.item, in: personal, account: account)
    else { return nil }
    if let recorded = record.draftHandoffOrigin, !recorded.matchesLocation(origin) { return nil }
    return origin
  }

  @MainActor
  init?(record: OfflineRecord, scene: AppLockSceneState.ID?, store: AppStore) {
    guard let account = store.selectedAccount, store.library.offline.contains(record),
      store.library.isAccountAdmitted(account.id),
      let access = try? store.openLocalTextDrafts(ownerScene: scene),
      let origin = Self.origin(for: record, in: store)
    else { return nil }
    self.access = access
    self.record = record
    self.origin = origin
  }

  @MainActor
  func isCurrent(in store: AppStore) -> Bool {
    store.isLocalTextDraftAccessCurrent(access) && store.library.offline.contains(record)
      && store.library.isAccountAdmitted(record.accountID)
      && Self.origin(for: record, in: store)?.matchesLocation(origin) == true
  }
}

extension AppStore {
  func receiveSavedDraftHandoff(
    _ selection: SavedDraftHandoff, code: String
  ) async throws -> NewTextDraftSession {
    try Task.checkCancellation()
    guard DraftHandoffCodec.isValidCode(code) else { throw DraftHandoffError.invalidCode }
    guard selection.isCurrent(in: self) else { throw CancellationError() }
    let root = try savedDraftInspectionRoot(selection.access)
    let record = selection.record
    let bytes = try await network {
      try OfflineCatalog(root: root).readSavedCopy(
        record, accountID: record.accountID, maximumBytes: DraftHandoffCodec.maxBytes)
    }
    try Task.checkCancellation()
    guard selection.isCurrent(in: self) else { throw CancellationError() }
    let opened = try DraftHandoffCodec.open(
      serverURL: DraftHandoffBinding.server(selection.origin.server),
      driveID: selection.origin.spaceID, bytes: bytes, code: code)
    return try importSavedDraft(opened, origin: selection.origin, access: selection.access)
  }
}
