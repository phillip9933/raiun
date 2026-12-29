import Foundation
import RaiunCore
import UIKit

struct NewTextDraftAccess: Identifiable, Sendable {
  let id = UUID()
  fileprivate let account: SavedAccount
  fileprivate let generation: UUID
  fileprivate let admission: AppLockController.Admission
  fileprivate let scene: AppLockSceneState.ID
  fileprivate let sceneRevision: UUID

  var quickNoteFormatKey: String { "quickNote.format." + account.id }

  fileprivate var cloudAccount: CloudAccount {
    CloudAccount(id: account.id, server: account.server, displayName: account.displayName)
  }
}

@MainActor
final class NewTextDraftSession {
  let id = UUID()
  let origin: NewTextDraftOrigin
  let kind: NewTextDraftKind
  fileprivate(set) var resumed: ResumedDocumentDraft?
  private let persisted: SavedNewTextDraft?
  let initialRecovery: NewTextDraftRecovery?
  fileprivate var recoveryID: UUID
  fileprivate var checkpoint: NewTextDraftRecovery.Summary?
  var hasRecoveryCheckpoint: Bool { checkpoint != nil }
  var saved: SavedNewTextDraft? { kind == .openCloudNote ? nil : persisted }
  var savedNote: SavedNewTextDraft? { kind == .openCloudNote ? persisted : nil }
  fileprivate let access: NewTextDraftAccess
  fileprivate let destination: OrdinaryFolderDestination?
  fileprivate let requireCopyDestination: (@MainActor @Sendable () throws -> Void)?
  fileprivate var draftID: UUID?
  fileprivate(set) var isQuickNote = false

  fileprivate init(
    access: NewTextDraftAccess, origin: NewTextDraftOrigin,
    destination: OrdinaryFolderDestination? = nil, saved: SavedNewTextDraft? = nil,
    kind: NewTextDraftKind = .plainText, recovery: NewTextDraftRecovery? = nil,
    requireCopyDestination: (@MainActor @Sendable () throws -> Void)? = nil
  ) {
    self.access = access
    self.origin = origin
    self.destination = destination
    self.requireCopyDestination = requireCopyDestination
    self.kind = kind
    persisted = saved
    initialRecovery = recovery
    recoveryID = recovery?.summary.id ?? UUID()
    checkpoint = recovery?.summary
    draftID = saved?.summary.id
  }
}

struct DraftUploadReview: Identifiable, Sendable {
  let id = UUID()
  let filename: String
  let destination: OrdinaryFolderDestination
  fileprivate let draftID: UUID
  fileprivate let revision: UUID
  fileprivate let publicationGeneration: UUID?
  fileprivate let sessionID: UUID
  fileprivate let url: URL
}

extension AppStore {
  func beginQuickNote(_ access: NewTextDraftAccess) throws -> QuickNotePresentation {
    try requireLocalTextDraftAccess(access)
    // An origin binds a draft, it never authorizes a write. Filing still
    // needs the current folder, a fresh grant and explicit confirmation.
    if case .failed(_, needsSignIn: true) = spaceDiscovery { throw CancellationError() }
    let cache = try QuickNotePersonalOriginStore(library: FileLibraryDisk.root())
    let origin: NewTextDraftOrigin
    if let personal = draftHandoffPersonal {
      origin = try cache.origin(for: personal, account: access.cloudAccount)
    } else {
      if case .loaded = spaceDiscovery { throw CancellationError() }
      guard spaces.isEmpty, library.isAccountAdmitted(access.account.id) else {
        throw CancellationError()
      }
      if let previous = try cache.load(account: access.cloudAccount) {
        origin = previous
      } else {
        let saved = library.offline.compactMap { SavedDraftHandoff.origin(for: $0, in: self) }
        guard let first = saved.first, saved.allSatisfy({ $0.matchesLocation(first) }) else {
          throw CancellationError()
        }
        origin = first
      }
    }
    let stored = UserDefaults.standard.string(forKey: access.quickNoteFormatKey)
    let kind = stored.flatMap(NewTextDraftKind.init(rawValue:)) ?? .markdown
    let session = NewTextDraftSession(access: access, origin: origin, kind: kind)
    session.isQuickNote = true
    return QuickNotePresentation(session: session)
  }

  func openLocalTextDrafts(ownerScene: AppLockSceneState.ID?) throws -> NewTextDraftAccess {
    let admission = try appLock.captureAdmission()
    guard let account = selectedAccount, let ownerScene,
      let sceneRevision = appLock.ownerSceneRevision(ownerScene)
    else { throw CancellationError() }
    let access = NewTextDraftAccess(
      account: account, generation: contextGeneration, admission: admission,
      scene: ownerScene, sceneRevision: sceneRevision)
    try requireLocalTextDraftAccess(access)
    return access
  }

  func isLocalTextDraftAccessCurrent(_ access: NewTextDraftAccess) -> Bool {
    !isUITest && contentIsReady && !recoveryRequired && !recoveryInProgress
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
      && appLock.accepts(access.admission)
      && appLock.ownerSceneRevision(access.scene) == access.sceneRevision
      && contextGeneration == access.generation
      && selectedAccount == access.account && accounts.contains(access.account)
      && selectedAccount?.id.utf8.elementsEqual(access.account.id.utf8) == true
      && selectedAccount.map({ FileVersionsContext.sameURL($0.server, access.account.server) })
        == true
  }

  func isLocalTextDraftSessionCurrent(_ session: NewTextDraftSession) -> Bool {
    isLocalTextDraftAccessCurrent(session.access)
      && (session.destination.map { draftDestinationIsCurrent($0, session: session) } ?? true)
  }

  func prepareNewTextDraft(
    in destination: OrdinaryFolderDestination, ownerScene: AppLockSceneState.ID?,
    kind: NewTextDraftKind = .plainText
  ) async throws -> NewTextDraftSession {
    try await prepareNewTextDraft(
      in: destination, ownerScene: ownerScene, kind: kind, requireCopyDestination: nil)
  }

  func prepareExistingNoteCopyDraft(
    to destination: ExistingNoteCopyDestination, ownerScene: AppLockSceneState.ID?,
    source: ExistingCloudNoteSession
  ) async throws -> NewTextDraftSession {
    guard source.selection.access.ownsScene(ownerScene) else { throw CancellationError() }
    return try await prepareNewTextDraft(
      in: destination.folder, ownerScene: ownerScene, kind: .openCloudNote,
      requireCopyDestination: { [weak self] in
        guard let self else { throw CancellationError() }
        try self.requireNoteCopyDestination(destination, session: source)
      })
  }

  private func prepareNewTextDraft(
    in destination: OrdinaryFolderDestination, ownerScene: AppLockSceneState.ID?,
    kind: NewTextDraftKind, requireCopyDestination: (@MainActor @Sendable () throws -> Void)?
  ) async throws -> NewTextDraftSession {
    let access = try openLocalTextDrafts(ownerScene: ownerScene)
    guard destination.session.account == access.account else { throw CancellationError() }
    try requireDraftPreparation(destination, access: access, copy: requireCopyDestination)
    let authorization = try await credential(access.account)
    try requireDraftPreparation(destination, access: access, copy: requireCopyDestination)
    let client = makeClient(access.account)
    let space = destination.space
    let folder = destination.folder
    let folderID = destination.folderItemID
    try await network { [weak self] in
      guard let self else { throw CancellationError() }
      try await self.requireLocalTextDraftAccess(access)
      try await requireCopyDestination?()
      try await client.verifyNewTextDraftFolder(
        folder, expectedID: folderID, in: space, credential: authorization)
    }
    try requireDraftPreparation(destination, access: access, copy: requireCopyDestination)
    let origin = try NewTextDraftOrigin(
      account: access.cloudAccount, space: space, folderID: folderID, folderURL: folder,
      folderName: destination.folderName)
    return NewTextDraftSession(
      access: access, origin: origin, destination: destination, kind: kind,
      requireCopyDestination: requireCopyDestination)
  }

  private func requireDraftPreparation(
    _ destination: OrdinaryFolderDestination, access: NewTextDraftAccess,
    copy: (@MainActor @Sendable () throws -> Void)?
  ) throws {
    try requireLocalTextDraftAccess(access)
    if let copy {
      try copy()
    } else if !folderDestinationIsCurrent(destination) {
      throw CancellationError()
    }
  }

  private func draftDestinationIsCurrent(
    _ destination: OrdinaryFolderDestination, session: NewTextDraftSession
  ) -> Bool {
    guard let requireCopyDestination = session.requireCopyDestination else {
      return folderDestinationIsCurrent(destination)
    }
    guard session.destination?.id == destination.id else { return false }
    return (try? requireCopyDestination()) != nil
  }

  func localTextDrafts(_ access: NewTextDraftAccess) throws -> NewTextDraftInventory {
    try requireLocalTextDraftAccess(access)
    return try library.localTextDraftDisk().list(account: access.cloudAccount)
  }

  func existingDocumentDrafts(_ access: NewTextDraftAccess) throws -> ExistingDocumentDraftInventory
  {
    try requireLocalTextDraftAccess(access)
    return try TextDraftStore(library: FileLibraryDisk.root()).inventory(
      account: access.cloudAccount, spaces: spaces)
  }

  func resumeDocumentDraft(
    _ summary: ExistingDocumentDraftSummary, access: NewTextDraftAccess
  ) throws -> NewTextDraftSession {
    try requireLocalTextDraftAccess(access)
    let draft = try TextDraftStore(library: FileLibraryDisk.root()).resume(
      summary, account: access.cloudAccount)
    if summary.kind == .openCloudNote { try OCNoteImport.validateBytes(draft.body) }
    // The original folder ID is not in legacy drafts. An interruption recovery is
    // a separate copy at the known Space root, never a replacement for this file.
    let space = summary.space
    let recoveryOrigin = try NewTextDraftOrigin(
      account: access.cloudAccount, space: space, folderID: space.rootItemID,
      folderURL: space.davRoot, folderName: space.name)
    let session = NewTextDraftSession(access: access, origin: recoveryOrigin, kind: summary.kind)
    session.resumed = draft
    return session
  }

  func saveResumedDraft(
    _ session: NewTextDraftSession, body: Data, revision: UUID?
  ) throws -> UUID {
    try requireLocalTextDraftAccess(session.access)
    guard let draft = session.resumed, draft.summary.id == revision else {
      throw TextDraftError.changed
    }
    if session.kind == .openCloudNote { try OCNoteImport.validateBytes(body) }
    let updated = try TextDraftStore(library: FileLibraryDisk.root()).saveResumed(
      draft, body: body, account: session.access.cloudAccount)
    session.resumed = updated
    return updated.summary.id
  }

  func showExistingDocumentDraftFolder(
    _ summary: ExistingDocumentDraftSummary, access: NewTextDraftAccess
  ) async throws {
    try requireLocalTextDraftAccess(access)
    guard let context = searchContext() else { throw AccountSearchError.unavailable }
    let transport = browsingTransport(access.account, admission: access.admission) {
      try self.requireLocalTextDraftAccess(access)
    }
    let hydrator = SearchHydrator(account: access.cloudAccount, transport: transport)
    let authorization = try await credential(access.account)
    try requireLocalTextDraftAccess(access)
    let location = try await checkedSearchResult(context: context) {
      try await hydrator.resolveOrdinaryFile(
        id: summary.itemID, url: summary.originalURL, in: summary.space, credential: authorization)
    }
    try requireLocalTextDraftAccess(access)
    let disk = try TextDraftStore(library: FileLibraryDisk.root())
    let currentRevision: UUID?
    if summary.kind == .openCloudNote {
      let scope = try CloudNoteDraftScope(
        account: access.cloudAccount, space: location.space, item: location.item)
      currentRevision = try disk.loadCloudNote(scope)?.revision
    } else {
      let scope = try TextDraftScope(
        account: access.cloudAccount, space: location.space, item: location.item)
      currentRevision = try disk.load(scope)?.revision
    }
    guard currentRevision == summary.id else { throw TextDraftError.changed }
    try installSearchLocation(location, context: context)
  }

  func newDraftRecoveries(_ access: NewTextDraftAccess) throws -> NewTextDraftRecoveryInventory {
    try requireLocalTextDraftAccess(access)
    return try library.localTextDraftDisk().listRecovery(
      account: access.cloudAccount, key: NewDraftRecoveryKey.read())
  }

  func openNewDraftRecovery(
    _ summary: NewTextDraftRecovery.Summary, access: NewTextDraftAccess, separately: Bool = false
  ) throws -> NewTextDraftSession {
    try requireLocalTextDraftAccess(access)
    guard let key = try NewDraftRecoveryKey.read() else { throw TextDraftError.localStorage }
    let disk = try library.localTextDraftDisk()
    let recovery: NewTextDraftRecovery
    let base: SavedNewTextDraft?
    if separately {
      recovery = try disk.recoverSeparately(summary, account: access.cloudAccount, key: key)
      base = nil
    } else {
      (recovery, base) = try disk.openRecovery(summary, account: access.cloudAccount, key: key)
    }
    if summary.kind == .openCloudNote { try OCNoteImport.validateBytes(recovery.body) }
    return NewTextDraftSession(
      access: access, origin: recovery.summary.origin, saved: base, kind: recovery.summary.kind,
      recovery: recovery)
  }

  func checkpointNewDraft(
    name: String, body: Data, in session: NewTextDraftSession, revision: UUID?
  ) throws {
    try Task.checkCancellation()
    guard isLocalTextDraftSessionCurrent(session) else { throw CancellationError() }
    if session.kind == .openCloudNote { try OCNoteImport.validateBytes(body) }
    let account = session.access.cloudAccount
    let disk = try library.localTextDraftDisk()
    let base: NewTextDraftSummary?
    if let id = session.draftID {
      guard activeDraftUploads[id] == nil,
        let saved = try disk.load(id, account: account, kind: session.kind),
        saved.summary.revision == revision
      else { throw TextDraftError.changed }
      base = saved.summary
    } else {
      guard revision == session.resumed?.summary.id else { throw TextDraftError.changed }
      base = nil
    }
    session.checkpoint = try disk.checkpoint(
      session.recoveryID, expectedCheckpoint: session.checkpoint?.revision, account: account,
      origin: session.origin, kind: session.kind,
      basename: session.resumed.map { NewTextDraftStore.recoveryBasename(for: $0.summary) } ?? name,
      body: body, base: base,
      key: NewDraftRecoveryKey.loadOrCreate())
  }

  /// A completed manual Save owns a newer revision. An older copy that cannot be
  /// removed stays visible in Drafts and no longer owns this editor's recovery slot.
  func finishNewDraftSave(_ session: NewTextDraftSession) throws {
    do {
      try removeNewDraftCheckpoint(session)
    } catch {
      session.checkpoint = nil
      session.recoveryID = UUID()
      throw error
    }
  }

  func removeNewDraftCheckpoint(_ session: NewTextDraftSession) throws {
    guard isLocalTextDraftSessionCurrent(session) else { throw CancellationError() }
    if let summary = session.checkpoint {
      try discardNewDraftRecovery(summary, access: session.access)
      session.checkpoint = nil
    }
  }

  func discardNewDraftRecovery(
    _ summary: NewTextDraftRecovery.Summary, access: NewTextDraftAccess
  ) throws {
    try requireLocalTextDraftAccess(access)
    guard let key = try NewDraftRecoveryKey.read() else { throw TextDraftError.localStorage }
    try library.localTextDraftDisk().discardRecovery(
      summary, account: access.cloudAccount, key: key)
  }

  func openLocalTextDraft(
    _ summary: NewTextDraftSummary, access: NewTextDraftAccess
  ) throws -> NewTextDraftSession {
    try requireLocalTextDraftAccess(access)
    let disk = try library.localTextDraftDisk()
    let saved = try disk.load(summary.id, account: access.cloudAccount, kind: summary.kind)
    guard let saved, saved.summary.revision == summary.revision, saved.summary.kind == summary.kind
    else { throw TextDraftError.changed }
    return NewTextDraftSession(
      access: access, origin: saved.summary.origin, saved: saved, kind: summary.kind)
  }

  func importSavedDraft(
    _ opened: OpenedDraftHandoff, origin: NewTextDraftOrigin, access: NewTextDraftAccess
  ) throws -> NewTextDraftSession {
    try requireLocalTextDraftAccess(access)
    let name = try ReceivedDraftName(opened.name)
    let session = NewTextDraftSession(access: access, origin: origin, kind: name.kind)
    let saved: SavedNewTextDraft
    if name.kind == .openCloudNote {
      saved = try saveLocalNoteDraft(
        baseName: name.base, body: Data(opened.text.utf8), in: session, revision: nil)
    } else {
      saved = try saveLocalTextDraft(
        baseName: name.base, text: opened.text, in: session, revision: nil)
    }
    return try openLocalTextDraft(saved.summary, access: access)
  }

  func savedDraftInspectionRoot(_ access: NewTextDraftAccess) throws -> URL {
    try requireLocalTextDraftAccess(access)
    return try library.offlineInspectionRoot(
      accountID: access.account.id, admission: access.admission)
  }

  func saveLocalTextDraft(
    baseName: String, text: String, in session: NewTextDraftSession, revision: UUID?
  ) throws -> SavedNewTextDraft {
    guard session.kind != .openCloudNote else { throw TextDraftError.changed }
    guard text.utf8.count <= TextEditorDocument.maximumBytes else {
      throw TextEditorError.oversized
    }
    return try saveLocalDraft(
      baseName: baseName, body: Data(text.utf8), in: session, revision: revision)
  }

  func saveLocalNoteDraft(
    baseName: String, body: Data, in session: NewTextDraftSession, revision: UUID?
  ) throws -> SavedNewTextDraft {
    guard session.kind == .openCloudNote else { throw TextDraftError.changed }
    try OCNoteImport.validateBytes(body)
    return try saveLocalDraft(baseName: baseName, body: body, in: session, revision: revision)
  }

  func saveLocalTextCopy(
    _ document: TextEditorDocument, basename: String, session: NewTextDraftSession,
    recoveryBytes: Data? = nil
  ) throws -> SavedNewTextDraft {
    try Task.checkCancellation()
    guard isLocalTextDraftSessionCurrent(session), session.draftID == nil,
      session.kind == NewTextDraftKind(copyingTextNamed: document.item.name)
    else { throw CancellationError() }
    _ = try NewTextDraftStore.copyFilename(
      basename, kind: session.kind, differentFrom: document.item.name)
    let saved = try library.localTextDraftDisk().create(
      account: session.access.cloudAccount, origin: session.origin, basename: basename,
      body: recoveryBytes ?? document.encodedBytes, kind: session.kind)
    session.draftID = saved.summary.id
    return saved
  }

  func saveRecoveredLocalDraft(
    _ document: TextEditorDocument, basename: String, in session: NewTextDraftSession
  ) throws {
    guard session.draftID == nil, session.kind == FileVersionDraftRecovery.kind(for: document.item)
    else { throw TextDraftError.changed }
    _ = try NewTextDraftStore.copyFilename(
      basename, kind: session.kind, differentFrom: document.item.name)
    _ = try saveLocalDraft(
      baseName: basename, body: document.encodedBytes, in: session, revision: nil)
  }

  private func saveLocalDraft(
    baseName: String, body: Data, in session: NewTextDraftSession, revision: UUID?
  ) throws -> SavedNewTextDraft {
    try Task.checkCancellation()
    guard session.resumed == nil, isLocalTextDraftSessionCurrent(session) else {
      throw CancellationError()
    }
    let disk = try library.localTextDraftDisk()
    let account = session.access.cloudAccount
    if let checkpoint = session.checkpoint {
      // Another window may have saved newer edits without changing the base.
      // Check both revisions on the main actor before writing either kind of draft.
      guard let key = try NewDraftRecoveryKey.read() else { throw TextDraftError.localStorage }
      let (_, base) = try disk.openRecovery(checkpoint, account: account, key: key)
      guard base?.summary.id == session.draftID, base?.summary.revision == revision
      else { throw TextDraftError.changed }
    }
    if let draftID = session.draftID, let revision {
      guard activeDraftUploads[draftID] == nil else { throw TextDraftError.changed }
      return try disk.replace(
        draftID, account: account, expectedRevision: revision, basename: baseName, body: body,
        kind: session.kind)
    }
    guard session.draftID == nil, revision == nil else { throw TextDraftError.changed }
    let saved = try disk.create(
      account: account, origin: session.origin, basename: baseName, body: body, kind: session.kind)
    session.draftID = saved.summary.id
    return saved
  }

  func deleteLocalTextDraft(_ saved: NewTextDraftSummary, access: NewTextDraftAccess) throws {
    try requireLocalTextDraftAccess(access)
    guard activeDraftUploads[saved.id] == nil else { throw TextDraftError.changed }
    try library.localTextDraftDisk().discard(
      saved.id, account: access.cloudAccount, expectedRevision: saved.revision)
  }

  private func requireLocalTextDraftAccess(_ access: NewTextDraftAccess) throws {
    try Task.checkCancellation()
    guard isLocalTextDraftAccessCurrent(access) else { throw CancellationError() }
  }
}

extension AppStore {
  func draftUploadDestination(_ session: NewTextDraftSession) -> OrdinaryFolderDestination? {
    guard session.resumed == nil, isLocalTextDraftSessionCurrent(session),
      let destination = session.destination ?? folderDestination(),
      draftDestinationIsCurrent(destination, session: session)
    else { return nil }
    let origin = session.origin
    let account = destination.session.account
    guard origin.accountID.utf8.elementsEqual(account.id.utf8),
      FileVersionsContext.sameURL(origin.server, account.server),
      origin.spaceID.utf8.elementsEqual(destination.space.id.utf8),
      origin.rootID.utf8.elementsEqual(destination.space.rootItemID.utf8),
      FileVersionsContext.sameURL(origin.rootURL, destination.space.davRoot),
      origin.folderID.utf8.elementsEqual(destination.folderItemID.utf8),
      FileVersionsContext.sameURL(origin.folderURL, destination.folder)
    else { return nil }
    return destination
  }

  func reviewDraftUpload(
    _ session: NewTextDraftSession, revision: UUID
  ) throws -> DraftUploadReview {
    try Task.checkCancellation()
    guard let destination = draftUploadDestination(session),
      let draftID = session.draftID, activeDraftUploads[draftID] == nil
    else { throw UploadAdmissionError.destinationChanged }
    guard
      let saved = try loadDraft(draftID, session: session),
      saved.summary.revision == revision, saved.summary.publication == nil
    else { throw TextDraftError.changed }
    let name = saved.summary.filename
    let url = try makeClient(session.access.account).childURL(
      name: name, parent: destination.folder, in: destination.space)
    return DraftUploadReview(
      filename: name, destination: destination, draftID: draftID, revision: revision,
      publicationGeneration: saved.summary.publicationGeneration, sessionID: session.id, url: url)
  }

  func uploadDraft(
    _ review: DraftUploadReview, session: NewTextDraftSession,
    verifyCopy: Bool = false,
    requireOrigin: @escaping @MainActor @Sendable () throws -> Void = {}
  ) async throws -> ScanBatchUpload.Outcome {
    try Task.checkCancellation()
    try requireOrigin()
    guard activeDraftUploads[review.draftID] == nil else { throw TextDraftError.changed }
    let record = try checkedDraftUpload(review, session: session)
    let destination = review.destination
    let lease = ScanBatchAdmission()
    activeDraftUploads[review.draftID] = lease
    defer {
      lease.revoke()
      activeDraftUploads[review.draftID] = nil
    }
    let account = session.access.account
    let client = makeClient(account)
    let expectedBytes = record.body
    let receipt = GeneratedUploadReceipt()
    let verifyWrite: (@MainActor (AccessCredential) async throws -> Void)?
    if verifyCopy {
      verifyWrite = { authorization in
        try lease.require()
        try requireOrigin()
        let client = self.makeClient(account)
        let richNote = session.kind == .openCloudNote
        try await self.network {
          try await client.verifyGeneratedDocumentCopy(
            at: review.url, in: destination.space, parent: destination.folder,
            parentID: destination.folderItemID, credential: authorization, bytes: expectedBytes,
            richNote: richNote, requireCurrent: { try await requireOrigin() })
        }
        try lease.require()
        try requireOrigin()
      }
    } else {
      verifyWrite = nil
    }
    guard
      let transfer = library.upload(
        generated: expectedBytes, maximumBytes: session.kind.uploadByteLimit,
        contentType: session.kind.uploadContentType, name: review.filename, destination: review.url,
        space: destination.space, account: account, condition: .createOnly,
        checkAdmission: { try lease.require() }, receipt: receipt,
        beforeSubmit: {
          try lease.require()
          try requireOrigin()
          guard try self.checkedDraftUpload(review, session: session).body == expectedBytes else {
            throw TextDraftError.changed
          }
          let marker = try self.beginDraftPublication(review, session: session)
          guard marker.filename.utf8.elementsEqual(review.filename.utf8) else {
            throw TextDraftError.changed
          }
        },
        credential: {
          try lease.require()
          try requireOrigin()
          _ = try self.checkedDraftUpload(review, session: session)
          let credential = try await self.credential(account)
          try lease.require()
          try requireOrigin()
          _ = try self.checkedDraftUpload(review, session: session)
          try await client.verifyNewTextDraftFolder(
            destination.folder, expectedID: destination.folderItemID, in: destination.space,
            credential: credential)
          try lease.require()
          if session.requireCopyDestination != nil {
            try requireOrigin()
            _ = try self.checkedDraftUpload(review, session: session)
          }
          return credential
        },
        verifyWrite: verifyWrite)
    else { return .notSent }
    let library = library
    await withTaskCancellationHandler {
      await library.waitForAccountTask(transfer)
    } onCancel: {
      lease.revoke()
      Task { @MainActor in library.cancel(transfer) }
    }
    if receipt.result == .uploaded, isLocalTextDraftSessionCurrent(session),
      draftDestinationIsCurrent(review.destination, session: session),
      let marker = try? draftPublication(session),
      marker.originalRevision == review.revision,
      marker.filename.utf8.elementsEqual(review.filename.utf8)
    {
      try? clearDraftPublication(marker, draftID: review.draftID, session: session)
    }
    // The on-device draft remains available regardless of transfer outcome.
    return receipt.result
  }

  func reviewLocalHandoff(
    _ session: NewTextDraftSession, revision: UUID?, name: String, body: Data,
    personal: CloudSpace
  ) throws -> EditorDraftHandoff {
    guard let source = draftUploadDestination(session), handoffPersonalIsCurrent(personal),
      let text = String(validating: body, as: UTF8.self)
    else { throw TextDraftError.changed }
    if session.kind == .openCloudNote { try OCNoteImport.validateBytes(body) }
    let filename = try NewTextDraftStore.handoffFilename(
      basename: name, body: body, kind: session.kind)
    let saved = try revision.map { try reviewDraftUpload(session, revision: $0) }
    guard session.draftID == saved?.draftID else { throw TextDraftError.changed }
    return try EditorDraftHandoff(
      personal: personal, source: source, reservation: saved?.draftID ?? session.id,
      name: filename, text: text,
      current: { store in
        store.draftUploadDestination(session) != nil && session.draftID == saved?.draftID
      },
      requireRevision: { store in
        if let saved { _ = try store.checkedDraftUpload(saved, session: session) }
      })
  }

  private func checkedDraftUpload(
    _ review: DraftUploadReview, session: NewTextDraftSession
  ) throws -> SavedNewTextDraft {
    try Task.checkCancellation()
    guard session.id == review.sessionID, session.draftID == review.draftID,
      draftUploadDestination(session) != nil,
      draftDestinationIsCurrent(review.destination, session: session)
    else { throw UploadAdmissionError.destinationChanged }
    guard
      let record = try loadDraft(review.draftID, session: session),
      record.summary.revision == review.revision, record.summary.publication == nil,
      record.summary.publicationGeneration == review.publicationGeneration,
      record.summary.filename.utf8.elementsEqual(review.filename.utf8)
    else { throw TextDraftError.changed }
    return record
  }

  private func loadDraft(_ draftID: UUID, session: NewTextDraftSession) throws -> SavedNewTextDraft?
  {
    let disk = try library.localTextDraftDisk()
    let account = session.access.cloudAccount
    return try disk.load(draftID, account: account, kind: session.kind)
  }

  private func beginDraftPublication(_ review: DraftUploadReview, session: NewTextDraftSession)
    throws -> NewNotePublicationMarker
  {
    let disk = try library.localTextDraftDisk()
    let account = session.access.cloudAccount
    return try disk.beginPublication(
      review.draftID, account: account, expectedRevision: review.revision,
      expectedPublicationGeneration: review.publicationGeneration, kind: session.kind)
  }

  private func clearDraftPublication(
    _ marker: NewNotePublicationMarker, draftID: UUID, session: NewTextDraftSession
  ) throws {
    let disk = try library.localTextDraftDisk()
    let account = session.access.cloudAccount
    try disk.clearPublication(
      draftID, account: account, attemptID: marker.attemptID, kind: session.kind)
  }

  func draftPublication(_ session: NewTextDraftSession) throws -> NewNotePublicationMarker? {
    guard isLocalTextDraftSessionCurrent(session),
      let draftID = session.draftID
    else { throw CancellationError() }
    return try loadDraft(draftID, session: session)?.summary.publication
  }

  func reconcileDraftPublication(
    _ marker: NewNotePublicationMarker, session: NewTextDraftSession
  ) async throws -> Bool {
    guard let destination = draftUploadDestination(session),
      let draftID = session.draftID, activeDraftUploads[draftID] == nil
    else { throw UploadAdmissionError.destinationChanged }
    func requireCurrent() throws {
      try Task.checkCancellation()
      guard isLocalTextDraftSessionCurrent(session),
        draftDestinationIsCurrent(destination, session: session),
        activeDraftUploads[draftID] == nil,
        try draftPublication(session)?.attemptID == marker.attemptID
      else { throw TextDraftError.changed }
    }
    try requireCurrent()
    let client = makeClient(session.access.account)
    let authorization = try await credential(session.access.account)
    try requireCurrent()
    try await network {
      try await client.verifyNewTextDraftFolder(
        destination.folder, expectedID: destination.folderItemID, in: destination.space,
        credential: authorization)
    }
    try requireCurrent()
    let url = try client.childURL(
      name: marker.filename, parent: destination.folder, in: destination.space)
    let request = try client.uploadRequest(
      to: url, in: destination.space, length: 0, contentType: session.kind.uploadContentType,
      condition: .createOnly, credential: authorization)
    let library = library
    let occupied = try await network {
      try await library.pickerUploadDestinationIsOccupied(request)
    }
    try requireCurrent()
    try clearDraftPublication(marker, draftID: draftID, session: session)
    return occupied
  }
}

extension NewTextDraftSummary {
  fileprivate var publication: NewNotePublicationMarker? {
    switch kind {
    case .plainText, .markdown: textPublication
    case .openCloudNote: notePublication
    }
  }
}

extension NewTextDraftKind {
  fileprivate var uploadContentType: String {
    switch self {
    case .plainText: "text/plain; charset=utf-8"
    case .markdown: "text/markdown; charset=utf-8"
    case .openCloudNote: "application/octet-stream"
    }
  }

  fileprivate var uploadByteLimit: Int64 {
    switch self {
    case .plainText, .markdown: Int64(TextEditorDocument.maximumBytes)
    case .openCloudNote: Int64(OCNoteImport.maximumBytes)
    }
  }
}
