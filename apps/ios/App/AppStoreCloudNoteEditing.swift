import Foundation
import RaiunCore

struct CloudNoteResourceKey: Hashable {
  fileprivate let identity: [Data]

  init(_ selection: CloudOCNoteSelection) {
    let account = selection.target.session.account
    identity = [
      account.id, account.server.absoluteString, account.username, selection.target.space.id,
      selection.target.space.rootItemID, selection.target.space.davRoot.absoluteString,
      selection.target.item.id,
    ].map { Data($0.utf8) }
  }
}

@MainActor
final class ExistingCloudNoteSession: Identifiable {
  let id = UUID()
  let selection: CloudOCNoteSelection
  let sceneRevision: UUID
  let source: VersionedCloudNote
  let scope: CloudNoteDraftScope
  let initialDraft: SavedCloudNoteDraft?
  let admission = ScanBatchAdmission()

  init(
    selection: CloudOCNoteSelection, sceneRevision: UUID, source: VersionedCloudNote,
    scope: CloudNoteDraftScope, initialDraft: SavedCloudNoteDraft?
  ) {
    self.selection = selection
    self.sceneRevision = sceneRevision
    self.source = source
    self.scope = scope
    self.initialDraft = initialDraft
  }

  func close() { admission.revoke() }
}

struct CloudNoteCopySnapshot: Identifiable, Sendable {
  let id = UUID()
  let bytes: Data
  let originalDraftRevision: UUID?
  var isRecoveryCopy = false
}

struct ExistingNoteCopyDestination: Identifiable, Sendable {
  let folder: OrdinaryFolderDestination
  fileprivate let editorID: UUID

  var id: UUID { folder.id }

  fileprivate init(folder: OrdinaryFolderDestination, editorID: UUID) {
    self.folder = folder
    self.editorID = editorID
  }

  #if DEBUG
    // DEV-LIMIT(IOS-024): Synthetic locator for the presentation-only review fixture.
    static func reviewFixture(_ folder: OrdinaryFolderDestination) -> Self {
      Self(folder: folder, editorID: UUID())
    }
  #endif
}

struct ExistingCloudNoteReview: Identifiable {
  let id = UUID()
  let sessionID: UUID
  let draft: SavedCloudNoteDraft
}

enum ExistingCloudNoteSaveOutcome {
  case saved, notSent, needsRefresh, unconfirmed
}

@MainActor
private final class CloudNoteReplacementPreflight {
  var requiresRefresh = false
}

extension AppStore {
  func existingCloudNoteSession(
    _ selection: CloudOCNoteSelection, revision: UUID, originalBytes: Data
  ) throws -> ExistingCloudNoteSession {
    try requireCloudOCNote(selection, revision: revision)
    let target = selection.target
    let account = target.session.account
    guard let version = target.item.etag else { throw TextEditorError.invalidVersion }
    let source = try VersionedCloudNote(
      item: target.item, bytes: originalBytes, verifiedETag: version)
    let scope = try CloudNoteDraftScope(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName),
      space: target.space, item: target.item)
    let saved = try existingNoteDraftStore().loadCloudNote(scope)
    return ExistingCloudNoteSession(
      selection: selection, sceneRevision: revision, source: source, scope: scope,
      initialDraft: saved)
  }

  func existingNoteEditorIsCurrent(_ session: ExistingCloudNoteSession) -> Bool {
    (try? requireExistingNoteEditor(session)) != nil
  }

  func noteRecoveryKey(_ session: ExistingCloudNoteSession, draftRevision: UUID?)
    -> CloudNoteRecovery.Key?
  {
    guard existingNoteEditorIsCurrent(session) else { return nil }
    let selection = session.selection
    return CloudNoteRecovery.Key(
      scene: selection.access.scene, generation: contextGeneration,
      lockEpoch: appLock.presentationIdentity, resource: CloudNoteResourceKey(selection).identity,
      url: Data(selection.target.item.url.absoluteString.utf8),
      version: Data(session.source.baseETag.utf8), source: session.source.encodedBytes,
      draftRevision: draftRevision)
  }

  func saveExistingNoteDraft(
    _ encodedBytes: Data, session: ExistingCloudNoteSession, replacing revision: UUID?
  ) throws -> SavedCloudNoteDraft {
    try requireExistingNoteEditor(session)
    guard activeCloudNoteReplacements[CloudNoteResourceKey(session.selection)] == nil else {
      throw TextDraftError.changed
    }
    let disk = try existingNoteDraftStore()
    if let saved = try disk.loadCloudNote(session.scope) {
      guard saved.revision == revision, isExistingNoteDraftCurrent(saved, session: session)
      else { throw TextDraftError.changed }
    }
    let document = try session.source.replacingSnapshot(encodedBytes)
    return try disk.saveCloudNote(document, in: session.scope, expectedRevision: revision)
  }

  func discardExistingNoteDraft(_ revision: UUID, session: ExistingCloudNoteSession) throws {
    try requireExistingNoteEditor(session)
    guard activeCloudNoteReplacements[CloudNoteResourceKey(session.selection)] == nil else {
      throw TextDraftError.changed
    }
    try existingNoteDraftStore().discardCloudNote(session.scope, expectedRevision: revision)
  }

  func isExistingNoteDraftCurrent(
    _ draft: SavedCloudNoteDraft, session: ExistingCloudNoteSession
  ) -> Bool {
    draft.baseETag.utf8.elementsEqual(session.source.baseETag.utf8)
      && draft.originalURL.absoluteString.utf8.elementsEqual(
        session.selection.target.item.url.absoluteString.utf8)
  }

  func reviewExistingNoteReplacement(
    _ session: ExistingCloudNoteSession, revision: UUID
  ) throws -> ExistingCloudNoteReview {
    try requireExistingNoteEditor(session)
    guard activeCloudNoteReplacements[CloudNoteResourceKey(session.selection)] == nil,
      let draft = try existingNoteDraftStore().loadCloudNote(session.scope),
      draft.revision == revision, isExistingNoteDraftCurrent(draft, session: session)
    else { throw TextDraftError.changed }
    return ExistingCloudNoteReview(sessionID: session.id, draft: draft)
  }

  func replaceExistingCloudNote(
    _ review: ExistingCloudNoteReview, session: ExistingCloudNoteSession,
    onQueued: (String) -> Void = { _ in }
  ) async throws -> ExistingCloudNoteSaveOutcome {
    let key = CloudNoteResourceKey(session.selection)
    guard activeCloudNoteReplacements[key] == nil else { throw TextDraftError.changed }
    try requireExistingNoteReview(review, session: session)
    let lease = ScanBatchAdmission()
    activeCloudNoteReplacements[key] = lease
    defer {
      lease.revoke()
      activeCloudNoteReplacements[key] = nil
    }
    let target = session.selection.target
    let account = target.session.account
    let client = makeClient(account)
    let (item, space) = (target.item, target.space)
    let editorAdmission = session.admission
    let preflight = CloudNoteReplacementPreflight()
    let receipt = GeneratedUploadReceipt()
    guard
      let transfer = library.upload(
        generated: review.draft.encodedBytes, maximumBytes: Int64(VersionedCloudNote.maximumBytes),
        contentType: VersionedCloudNote.contentType, name: target.item.name,
        destination: target.item.url, space: target.space, account: account,
        condition: .replace(expectedETag: review.draft.baseETag),
        checkAdmission: {
          try lease.require()
          try editorAdmission.require()
        },
        receipt: receipt,
        beforeSubmit: {
          try lease.require()
          try self.requireExistingNoteReview(review, session: session)
        },
        credential: {
          try lease.require()
          try self.requireExistingNoteReview(review, session: session)
          let credential = try await self.credential(account)
          try self.requireExistingNoteReview(review, session: session)
          do {
            try await self.network {
              try await client.checkCloudNoteForReplacement(
                item, in: space, credential: credential)
            }
          } catch let error as CloudError {
            switch error {
            case .preconditionRequired, .http(404), .http(409), .http(412), .invalidResponse:
              preflight.requiresRefresh = true
            default: break
            }
            throw error
          }
          try lease.require()
          try self.requireExistingNoteReview(review, session: session)
          return credential
        },
        verifyWrite: { authorization in
          try await self.verifyExistingEditorWrite(
            target, previousETag: review.draft.baseETag, expectedBytes: review.draft.encodedBytes,
            richNote: true, credential: authorization,
            requireCurrent: { try self.requireExistingNoteReview(review, session: session) })
        })
    else { return .notSent }
    do {
      try existingNoteDraftStore().recordNoteTransfer(
        transfer, in: session.scope, revision: review.draft.revision)
    } catch {
      library.cancel(transfer)
      throw error
    }
    onQueued(transfer)
    let library = library
    await withTaskCancellationHandler {
      await library.waitForAccountTask(transfer)
    } onCancel: {
      lease.revoke()
      Task { @MainActor in library.cancel(transfer) }
    }
    switch receipt.result {
    case .uploaded:
      if existingNoteEditorIsCurrent(session) {
        try? existingNoteDraftStore().discardCloudNote(
          session.scope, expectedRevision: review.draft.revision)
      }
      return .saved
    case .notSent, .occupied: return preflight.requiresRefresh ? .needsRefresh : .notSent
    case .unknown: return .unconfirmed
    }
  }

  func noteCopyRoot(_ session: ExistingCloudNoteSession) -> ExistingNoteCopyDestination? {
    guard existingNoteEditorIsCurrent(session) else { return nil }
    let target = session.selection.target
    let space = target.space
    return ExistingNoteCopyDestination(
      folder: OrdinaryFolderDestination(
        session: target.session, space: space, folder: space.davRoot, folderName: space.name,
        folderItemID: space.rootItemID),
      editorID: session.id)
  }

  func noteCopyFolders(
    in parent: ExistingNoteCopyDestination, session: ExistingCloudNoteSession
  ) async throws -> [ExistingNoteCopyDestination] {
    try requireNoteCopyDestination(parent, session: session)
    let folder = parent.folder
    let account = folder.session.account
    let client = makeClient(account)
    let authorization = try await credential(account)
    try requireNoteCopyDestination(parent, session: session)
    let items = try await network {
      try await self.requireNoteCopyDestination(parent, session: session)
      try await client.verifyNewTextDraftFolder(
        folder.folder, expectedID: folder.folderItemID, in: folder.space,
        credential: authorization)
      try await self.requireNoteCopyDestination(parent, session: session)
      return try await client.verifiedFolderChildren(
        at: folder.folder, expectedID: folder.folderItemID, in: folder.space,
        credential: authorization)
    }
    try requireNoteCopyDestination(parent, session: session)
    return items.filter { $0.isFolder && !$0.isEncryptedBoundary }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      .map { item in
        ExistingNoteCopyDestination(
          folder: OrdinaryFolderDestination(
            session: folder.session, space: folder.space, folder: item.url,
            folderName: item.name, folderItemID: item.id),
          editorID: session.id)
      }
  }

  func requireNoteCopyDestination(
    _ destination: ExistingNoteCopyDestination, session: ExistingCloudNoteSession
  ) throws {
    try requireExistingNoteEditor(session)
    let target = session.selection.target
    guard destination.editorID == session.id,
      destination.folder.session.id == target.session.id,
      FileVersionsContext.sameSpace(destination.folder.space, target.space)
    else { throw UploadAdmissionError.destinationChanged }
  }

  func saveExistingNoteCopy(
    _ copy: CloudNoteCopySnapshot, basename: String, destination: OrdinaryFolderDestination,
    ownerScene: AppLockSceneState.ID?, session: ExistingCloudNoteSession,
    chosen: ExistingNoteCopyDestination? = nil
  ) async throws -> ScanBatchUpload.Outcome {
    let filename = try NewTextDraftStore.noteCopyFilename(
      basename, differentFrom: session.selection.target.item.name)
    try OCNoteImport.validateBytes(copy.bytes)
    let requireOriginal: @MainActor @Sendable () throws -> Void = {
      try self.requireExistingNoteCopy(
        copy, filename: filename, destination: destination, scene: ownerScene, session: session,
        chosen: chosen)
    }
    try requireOriginal()
    let target = session.selection.target
    let client = makeClient(target.session.account)
    let authorization = try await credential(target.session.account)
    try requireOriginal()
    try await checkedSearchResult(context: target.session) {
      _ = try await client.checkedDownloadRequest(
        for: target.item, in: target.space, credential: authorization,
        requireCurrent: { try await requireOriginal() })
    }
    try requireOriginal()
    let copySession: NewTextDraftSession
    if let chosen {
      copySession = try await prepareExistingNoteCopyDraft(
        to: chosen, ownerScene: ownerScene, source: session)
    } else {
      copySession = try await prepareNewTextDraft(
        in: destination, ownerScene: ownerScene, kind: .openCloudNote)
    }
    try requireOriginal()
    let saved = try saveLocalNoteDraft(
      baseName: basename, body: copy.bytes, in: copySession, revision: nil)
    do {
      let review = try reviewDraftUpload(copySession, revision: saved.summary.revision)
      return try await uploadDraft(
        review, session: copySession, verifyCopy: true, requireOrigin: requireOriginal)
    } catch {
      // The separate draft already exists. The original draft stays as it was.
      return .notSent
    }
  }

  func reviewNoteHandoff(
    _ copy: CloudNoteCopySnapshot, session: ExistingCloudNoteSession,
    scene: AppLockSceneState.ID?, personal: CloudSpace
  ) throws -> EditorDraftHandoff {
    guard let source = folderDestination() else { throw UploadAdmissionError.destinationChanged }
    try requireExistingNoteOrigin(copy, destination: source, scene: scene, session: session)
    try OCNoteImport.validateBytes(copy.bytes)
    let snapshot = try session.source.replacingSnapshot(copy.bytes)
    guard let text = String(validating: snapshot.encodedBytes, as: UTF8.self) else {
      throw DraftHandoffError.invalidPayload
    }
    return try EditorDraftHandoff(
      personal: personal, source: source, reservation: session.id,
      name: snapshot.item.name, text: text,
      current: { store in
        store.existingNoteEditorIsCurrent(session) && store.folderDestinationIsCurrent(source)
      },
      requireRevision: { store in
        try store.requireExistingNoteOrigin(
          copy, destination: source, scene: scene, session: session)
      })
  }

  private func requireExistingNoteCopy(
    _ copy: CloudNoteCopySnapshot, filename: String, destination: OrdinaryFolderDestination,
    scene: AppLockSceneState.ID?, session: ExistingCloudNoteSession,
    chosen: ExistingNoteCopyDestination?
  ) throws {
    try requireExistingNoteOrigin(
      copy, destination: destination, scene: scene, session: session, chosen: chosen)
    let target = session.selection.target
    let client = makeClient(target.session.account)
    let url = try client.childURL(name: filename, parent: destination.folder, in: destination.space)
    guard !FileVersionsContext.sameURL(url, target.item.url) else {
      throw NewTextDraftError.invalidFilename
    }
  }

  private func requireExistingNoteOrigin(
    _ copy: CloudNoteCopySnapshot, destination: OrdinaryFolderDestination,
    scene: AppLockSceneState.ID?, session: ExistingCloudNoteSession,
    chosen: ExistingNoteCopyDestination? = nil
  ) throws {
    try requireExistingNoteEditor(session)
    let target = session.selection.target
    guard session.selection.access.ownsScene(scene),
      activeCloudNoteReplacements[CloudNoteResourceKey(session.selection)] == nil
    else { throw UploadAdmissionError.destinationChanged }
    if let chosen {
      try requireNoteCopyDestination(chosen, session: session)
      guard chosen.id == destination.id else { throw UploadAdmissionError.destinationChanged }
    } else {
      guard let sourceFolder = target.folder,
        FileVersionsContext.sameURL(sourceFolder, destination.folder),
        FileVersionsContext.sameSpace(target.space, destination.space),
        folderDestinationIsCurrent(destination)
      else { throw UploadAdmissionError.destinationChanged }
    }
    let saved = try existingNoteDraftStore().loadCloudNote(session.scope)
    guard saved?.revision == copy.originalDraftRevision else { throw TextDraftError.changed }
    if copy.isRecoveryCopy {
      guard let saved, saved.encodedBytes == copy.bytes,
        saved.originalURL.absoluteString.utf8.elementsEqual(target.item.url.absoluteString.utf8)
      else { throw TextDraftError.changed }
    } else if saved.map({ isExistingNoteDraftCurrent($0, session: session) }) == false {
      throw TextDraftError.changed
    }
  }

  private func requireExistingNoteEditor(_ session: ExistingCloudNoteSession) throws {
    try session.admission.require()
    try requireCloudOCNote(session.selection, revision: session.sceneRevision)
  }

  private func requireExistingNoteReview(
    _ review: ExistingCloudNoteReview, session: ExistingCloudNoteSession
  ) throws {
    try requireExistingNoteEditor(session)
    guard review.sessionID == session.id,
      let current = try existingNoteDraftStore().loadCloudNote(session.scope),
      current.revision == review.draft.revision, current.encodedBytes == review.draft.encodedBytes,
      isExistingNoteDraftCurrent(current, session: session)
    else { throw TextDraftError.changed }
  }

  private func existingNoteDraftStore() throws -> TextDraftStore {
    try TextDraftStore(library: FileLibraryDisk.root())
  }
}
