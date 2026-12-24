import Foundation
import RaiunCore

/// One explicitly reviewed snapshot. Sealing is local. Only confirmation can
/// submit the package, and a failed attempt cannot be replayed from this review.
@MainActor
final class EditorDraftHandoff: Identifiable {
  let id = UUID()
  private let personal: CloudSpace
  private let source: OrdinaryFolderDestination
  private let reservation: UUID
  private let sealed: SealedDraftHandoff
  private let current: @MainActor @Sendable (AppStore) -> Bool
  private let requireRevision: @MainActor @Sendable (AppStore) throws -> Void
  private var consumed = false

  init(
    personal: CloudSpace, source: OrdinaryFolderDestination, reservation: UUID,
    name: String, text: String,
    current: @escaping @MainActor @Sendable (AppStore) -> Bool,
    requireRevision: @escaping @MainActor @Sendable (AppStore) throws -> Void
  ) throws {
    guard personal.isPersonal == true, personal.isProject != true else {
      throw DraftHandoffError.invalidBinding
    }
    self.personal = personal
    self.source = source
    self.reservation = reservation
    self.current = current
    self.requireRevision = requireRevision
    sealed = try DraftHandoffCodec.seal(
      serverURL: DraftHandoffBinding.server(source.session.account.server),
      driveID: personal.id, name: name, text: text)
  }

  func isCurrent(in store: AppStore) -> Bool {
    store.handoffPersonalIsCurrent(personal) && current(store)
  }

  func send(in store: AppStore) async throws -> DraftHandoffCode {
    try Task.checkCancellation()
    guard !consumed, isCurrent(in: store), store.activeDraftUploads[reservation] == nil else {
      throw TextDraftError.changed
    }
    consumed = true
    try requireRevision(store)
    let lease = ScanBatchAdmission()
    store.activeDraftUploads[reservation] = lease
    defer {
      lease.revoke()
      if store.activeDraftUploads[reservation] === lease {
        store.activeDraftUploads[reservation] = nil
      }
    }
    return try await store.publishDraftHandoff(
      sealed, account: source.session.account, source: source, personal: personal, lease: lease
    ) { [weak store] in
      try lease.require()
      guard let store, store.activeDraftUploads[self.reservation] === lease,
        self.isCurrent(in: store)
      else { throw TextDraftError.changed }
      try self.requireRevision(store)
    }
  }
}

extension AppStore {
  func reviewEditorHandoff(
    _ document: TextEditorDocument, session: TextEditingSession, revision: UUID?,
    ownerScene: AppLockSceneState.ID?, personal: CloudSpace
  ) throws -> EditorDraftHandoff {
    let target = session.target
    let access = try openLocalTextDrafts(ownerScene: ownerScene)
    guard !target.item.isFolder, !target.item.isEncryptedBoundary,
      target.matches(document.item), target.isCurrent(in: self),
      document.baseETag.utf8.elementsEqual(session.document.baseETag.utf8),
      OCNoteExport.textSuffix(for: target.item.name) != nil,
      let folder = target.folder, let source = folderDestination(),
      FileVersionsContext.sameURL(source.folder, folder),
      FileVersionsContext.sameSpace(source.space, target.space)
    else { throw TextDraftError.changed }
    let scope = session.scope
    return try EditorDraftHandoff(
      personal: personal, source: source, reservation: target.id,
      name: target.item.name, text: document.text,
      current: { store in
        store.isLocalTextDraftAccessCurrent(access) && target.isCurrent(in: store)
          && store.folderDestinationIsCurrent(source)
      },
      requireRevision: { _ in
        let saved = try TextDraftStore(library: FileLibraryDisk.root()).load(scope)
        guard saved?.revision == revision else { throw TextDraftError.changed }
      })
  }
}
