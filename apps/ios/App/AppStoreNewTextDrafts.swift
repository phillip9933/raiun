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
    let saved = switch summary.kind {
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
    return try saveLocalDraft(baseName: baseName, body: Data(text.utf8), in: session, revision: revision)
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
    let saved = switch session.kind {
    case .plainText:
      try disk.create(account: account, origin: session.origin, basename: baseName, body: body)
    case .openCloudNote:
      try disk.createNote(account: account, origin: session.origin, basename: baseName, body: body)
    }
    session.draftID = saved.summary.id
    return saved
  }

  func deleteLocalTextDraft(_ saved: NewTextDraftSummary, access: NewTextDraftAccess) throws {
    try requireLocalTextDraftAccess(access)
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
