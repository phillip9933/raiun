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

  fileprivate var cloudAccount: CloudAccount {
    CloudAccount(id: account.id, server: account.server, displayName: account.displayName)
  }
}

@MainActor
final class NewTextDraftSession {
  let id = UUID()
  let origin: NewTextDraftOrigin
  let kind: NewTextDraftKind
  private let persisted: SavedNewTextDraft?
  var saved: SavedNewTextDraft? { kind == .plainText ? persisted : nil }
  var savedNote: SavedNewTextDraft? { kind == .openCloudNote ? persisted : nil }
  fileprivate let access: NewTextDraftAccess
  fileprivate let destination: OrdinaryFolderDestination?
  fileprivate var draftID: UUID?

  fileprivate init(
    access: NewTextDraftAccess, origin: NewTextDraftOrigin,
    destination: OrdinaryFolderDestination? = nil, saved: SavedNewTextDraft? = nil,
    kind: NewTextDraftKind = .plainText
  ) {
    self.access = access
    self.origin = origin
    self.destination = destination
    self.kind = kind
    persisted = saved
    draftID = saved?.summary.id
  }
}

struct NoteDraftUploadReview: Identifiable, Sendable {
  let id = UUID()
  let filename: String
  let destination: OrdinaryFolderDestination
  fileprivate let draftID: UUID
  fileprivate let revision: UUID
  fileprivate let sessionID: UUID
  fileprivate let url: URL
}

extension AppStore {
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
      && (session.destination.map { folderDestinationIsCurrent($0) } ?? true)
  }

  func prepareNewTextDraft(
    in destination: OrdinaryFolderDestination, ownerScene: AppLockSceneState.ID?,
    kind: NewTextDraftKind = .plainText
  ) async throws -> NewTextDraftSession {
    let access = try openLocalTextDrafts(ownerScene: ownerScene)
    guard folderDestinationIsCurrent(destination), destination.session.account == access.account
    else { throw CancellationError() }
    let authorization = try await credential(access.account)
    try requireLocalTextDraftAccess(access)
    guard folderDestinationIsCurrent(destination) else { throw CancellationError() }
    let client = makeClient(access.account)
    let space = destination.space
    let folder = destination.folder
    let folderID = destination.folderItemID
    try await network { [weak self] in
      guard let self else { throw CancellationError() }
      try await self.requireLocalTextDraftAccess(access)
      try await client.verifyNewTextDraftFolder(
        folder, expectedID: folderID, in: space, credential: authorization)
    }
    try requireLocalTextDraftAccess(access)
    guard folderDestinationIsCurrent(destination) else { throw CancellationError() }
    let origin = try NewTextDraftOrigin(
      account: access.cloudAccount, space: space, folderID: folderID, folderURL: folder,
      folderName: destination.folderName)
    return NewTextDraftSession(access: access, origin: origin, destination: destination, kind: kind)
  }

  func localTextDrafts(_ access: NewTextDraftAccess) throws -> NewTextDraftInventory {
    try requireLocalTextDraftAccess(access)
    return try localTextDraftDisk().list(account: access.cloudAccount)
  }

  func openLocalTextDraft(
    _ summary: NewTextDraftSummary, access: NewTextDraftAccess
  ) throws -> NewTextDraftSession {
    try requireLocalTextDraftAccess(access)
    let disk = try localTextDraftDisk()
    let saved =
      switch summary.kind {
      case .plainText: try disk.load(summary.id, account: access.cloudAccount)
      case .openCloudNote: try disk.loadNote(summary.id, account: access.cloudAccount)
      }
    guard let saved, saved.summary.revision == summary.revision, saved.summary.kind == summary.kind
    else { throw TextDraftError.changed }
    return NewTextDraftSession(
      access: access, origin: saved.summary.origin, saved: saved, kind: summary.kind)
  }

  func saveLocalTextDraft(
    baseName: String, text: String, in session: NewTextDraftSession, revision: UUID?
  ) throws -> SavedNewTextDraft {
    guard session.kind == .plainText else { throw TextDraftError.changed }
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

  private func saveLocalDraft(
    baseName: String, body: Data, in session: NewTextDraftSession, revision: UUID?
  ) throws -> SavedNewTextDraft {
    try Task.checkCancellation()
    guard isLocalTextDraftSessionCurrent(session) else { throw CancellationError() }
    let disk = try localTextDraftDisk()
    let account = session.access.cloudAccount
    if let draftID = session.draftID, let revision {
      guard activeNoteDraftUploads[draftID] == nil else { throw TextDraftError.changed }
      switch session.kind {
      case .plainText:
        return try disk.replace(
          draftID, account: account, expectedRevision: revision, basename: baseName, body: body)
      case .openCloudNote:
        return try disk.replaceNote(
          draftID, account: account, expectedRevision: revision, basename: baseName, body: body)
      }
    }
    guard session.draftID == nil, revision == nil else { throw TextDraftError.changed }
    let saved =
      switch session.kind {
      case .plainText:
        try disk.create(account: account, origin: session.origin, basename: baseName, body: body)
      case .openCloudNote:
        try disk.createNote(
          account: account, origin: session.origin, basename: baseName, body: body)
      }
    session.draftID = saved.summary.id
    return saved
  }

  func deleteLocalTextDraft(_ saved: NewTextDraftSummary, access: NewTextDraftAccess) throws {
    try requireLocalTextDraftAccess(access)
    guard activeNoteDraftUploads[saved.id] == nil else { throw TextDraftError.changed }
    try localTextDraftDisk().discard(
      saved.id, account: access.cloudAccount, expectedRevision: saved.revision)
  }

  private func requireLocalTextDraftAccess(_ access: NewTextDraftAccess) throws {
    try Task.checkCancellation()
    guard isLocalTextDraftAccessCurrent(access) else { throw CancellationError() }
  }

  private func localTextDraftDisk() throws -> NewTextDraftStore {
    try NewTextDraftStore(library: FileLibraryDisk.root())
  }
}

extension AppStore {
  func noteDraftUploadDestination(_ session: NewTextDraftSession) -> OrdinaryFolderDestination? {
    guard session.kind == .openCloudNote, isLocalTextDraftSessionCurrent(session),
      let destination = session.destination ?? folderDestination(),
      folderDestinationIsCurrent(destination)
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

  func reviewNoteDraftUpload(
    _ session: NewTextDraftSession, revision: UUID
  ) throws -> NoteDraftUploadReview {
    try Task.checkCancellation()
    guard let destination = noteDraftUploadDestination(session),
      let draftID = session.draftID, activeNoteDraftUploads[draftID] == nil
    else { throw UploadAdmissionError.destinationChanged }
    guard
      let saved = try localTextDraftDisk().loadNote(draftID, account: session.access.cloudAccount),
      saved.summary.revision == revision, saved.summary.notePublication == nil
    else { throw TextDraftError.changed }
    let name = saved.summary.filename
    let url = try makeClient(session.access.account).childURL(
      name: name, parent: destination.folder, in: destination.space)
    return NoteDraftUploadReview(
      filename: name, destination: destination, draftID: draftID, revision: revision,
      sessionID: session.id, url: url)
  }

  func uploadNoteDraft(
    _ review: NoteDraftUploadReview, session: NewTextDraftSession
  ) async throws -> ScanBatchUpload.Outcome {
    try Task.checkCancellation()
    guard activeNoteDraftUploads[review.draftID] == nil else { throw TextDraftError.changed }
    let record = try checkedNoteUpload(review, session: session)
    let destination = review.destination
    let lease = ScanBatchAdmission()
    activeNoteDraftUploads[review.draftID] = lease
    defer {
      lease.revoke()
      activeNoteDraftUploads[review.draftID] = nil
    }
    let account = session.access.account
    let client = makeClient(account)
    let expectedBytes = record.body
    let receipt = GeneratedUploadReceipt()
    guard
      let transfer = library.upload(
        generated: expectedBytes, maximumBytes: Int64(OCNoteImport.maximumBytes),
        contentType: "application/octet-stream", name: review.filename, destination: review.url,
        space: destination.space, account: account, condition: .createOnly,
        checkAdmission: { try lease.require() }, receipt: receipt,
        beforeSubmit: {
          try lease.require()
          guard try self.checkedNoteUpload(review, session: session).body == expectedBytes else {
            throw TextDraftError.changed
          }
          let marker = try self.localTextDraftDisk().beginNotePublication(
            review.draftID, account: session.access.cloudAccount, expectedRevision: review.revision)
          guard marker.filename.utf8.elementsEqual(review.filename.utf8) else {
            throw TextDraftError.changed
          }
        },
        credential: {
          try lease.require()
          _ = try self.checkedNoteUpload(review, session: session)
          let credential = try await self.credential(account)
          try lease.require()
          _ = try self.checkedNoteUpload(review, session: session)
          try await client.verifyNewTextDraftFolder(
            destination.folder, expectedID: destination.folderItemID, in: destination.space,
            credential: credential)
          try lease.require()
          return credential
        })
    else { return .notSent }
    let library = library
    await withTaskCancellationHandler {
      await library.waitForAccountTask(transfer)
    } onCancel: {
      lease.revoke()
      Task { @MainActor in library.cancel(transfer) }
    }
    if receipt.result == .uploaded, isLocalTextDraftSessionCurrent(session),
      folderDestinationIsCurrent(review.destination),
      let marker = try? noteDraftPublication(session),
      marker.originalRevision == review.revision,
      marker.filename.utf8.elementsEqual(review.filename.utf8)
    {
      try? localTextDraftDisk().clearNotePublication(
        review.draftID, account: session.access.cloudAccount, attemptID: marker.attemptID)
    }
    // The on-device draft remains available regardless of transfer outcome.
    return receipt.result
  }

  private func checkedNoteUpload(
    _ review: NoteDraftUploadReview, session: NewTextDraftSession
  ) throws -> SavedNewTextDraft {
    try Task.checkCancellation()
    guard session.id == review.sessionID, session.draftID == review.draftID,
      noteDraftUploadDestination(session) != nil, folderDestinationIsCurrent(review.destination)
    else { throw UploadAdmissionError.destinationChanged }
    guard
      let record = try localTextDraftDisk().loadNote(
        review.draftID, account: session.access.cloudAccount),
      record.summary.revision == review.revision, record.summary.notePublication == nil,
      record.summary.filename.utf8.elementsEqual(review.filename.utf8)
    else { throw TextDraftError.changed }
    return record
  }

  func noteDraftPublication(_ session: NewTextDraftSession) throws -> NewNotePublicationMarker? {
    guard session.kind == .openCloudNote, isLocalTextDraftSessionCurrent(session),
      let draftID = session.draftID
    else { throw CancellationError() }
    let record = try localTextDraftDisk().loadNote(draftID, account: session.access.cloudAccount)
    return record?.summary.notePublication
  }

  func reconcileNoteDraftPublication(
    _ marker: NewNotePublicationMarker, session: NewTextDraftSession
  ) async throws -> Bool {
    guard let destination = noteDraftUploadDestination(session),
      let draftID = session.draftID, activeNoteDraftUploads[draftID] == nil
    else { throw UploadAdmissionError.destinationChanged }
    func requireCurrent() throws {
      try Task.checkCancellation()
      guard isLocalTextDraftSessionCurrent(session), folderDestinationIsCurrent(destination),
        activeNoteDraftUploads[draftID] == nil,
        try noteDraftPublication(session)?.attemptID == marker.attemptID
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
      to: url, in: destination.space, length: 0, contentType: "application/octet-stream",
      condition: .createOnly, credential: authorization)
    let library = library
    let occupied = try await network {
      try await library.pickerUploadDestinationIsOccupied(request)
    }
    try requireCurrent()
    try localTextDraftDisk().clearNotePublication(
      draftID, account: session.access.cloudAccount, attemptID: marker.attemptID)
    return occupied
  }
}
