import Foundation
import RaiunCore
import UIKit

extension AppStore {
  func companionNotesSession(_ context: AccountSearchContext, in scene: AppLockSceneState.ID)
    throws -> CompanionNotesSession
  {
    guard serverConnectionIsCurrent(context, in: scene),
      let revision = appLock.ownerSceneRevision(scene)
    else { throw CancellationError() }
    return try CompanionNotesSession(
      store: self, context: context, scene: scene, revision: revision)
  }
}

/// Owns one foreground Notes presentation. The account credential is acquired per request.
@MainActor
final class CompanionNotesSession {
  private weak var store: AppStore?
  private let context: AccountSearchContext
  private let scene: AppLockSceneState.ID
  private let revision: UUID
  private let connection: UUID
  private let signIn: UUID
  private let admission: AppLockController.Admission
  private var open = true
  private var submitted: Set<UUID> = []

  fileprivate init(
    store: AppStore, context: AccountSearchContext, scene: AppLockSceneState.ID, revision: UUID
  ) throws {
    self.store = store
    self.context = context
    self.scene = scene
    self.revision = revision
    connection = store.browsingConnectionRevision
    signIn = store.browserSignInRevision
    admission = try store.appLock.captureAdmission()
    try requireCurrent()
  }

  var accountLabel: String { context.account.displayName }

  var isCurrent: Bool {
    guard open, let store else { return false }
    return store.serverConnectionIsCurrent(context, in: scene)
      && store.appLock.accepts(admission)
      && store.appLock.ownerSceneRevision(scene) == revision
      && store.browsingConnectionRevision == connection
      && store.browserSignInRevision == signIn
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
  }

  func invalidate() {
    open = false
  }

  func pendingSave() throws -> CompanionNoteSaveEvidence? {
    try requireCurrent()
    return try journal().load(account: cloudAccount, signIn: context.account.username)
  }

  func list() async throws -> [CompanionNoteSummary] {
    let (store, client, credential) = try await connectionForRequest()
    let notes = try await store.network { try await client.list(credential: credential) }
    try requireCurrent()
    return notes
  }

  func read(id: Int64) async throws -> CompanionNote {
    let (store, client, credential) = try await connectionForRequest()
    let note = try await store.network { try await client.read(id: id, credential: credential) }
    try requireCurrent()
    return note
  }

  func create(_ draft: CompanionNoteDraft) async throws -> CompanionNote {
    try requireCurrent()
    guard try pendingSave() == nil, submitted.insert(draft.id).inserted else {
      throw CompanionNotesError.saveUncertain
    }
    let (store, client, credential) = try await connectionForRequest()
    let note = try await store.networkMutation {
      try await client.create(draft, credential: credential) {
        try await self.beginSave(draft)
      }
    } onRetired: { _ in
      CompanionNotesError.saveUncertain
    }
    do {
      try requireCurrent()
      try finishSaveIfPresent(draft.id)
    } catch {
      // The save was read back, but an interrupted local cleanup keeps its exact check available.
      throw CompanionNotesError.saveUncertain
    }
    return note
  }

  func verifyCreated(id: UUID) async throws -> Bool {
    guard let evidence = try pendingSave(), evidence.id == id else {
      throw CompanionNotesError.saveUncertain
    }
    let (store, client, credential) = try await connectionForRequest()
    let verified = try await store.network {
      try await client.verifyCreated(evidence, credential: credential)
    }
    try requireCurrent()
    if verified {
      try finishSaveIfPresent(id)
    }
    return verified
  }

  private var cloudAccount: CloudAccount {
    let account = context.account
    return CloudAccount(id: account.id, server: account.server, displayName: account.displayName)
  }

  private func journal() throws -> CompanionNoteSaveJournal {
    try CompanionNoteSaveJournal(library: FileLibraryDisk.root())
  }

  private func finishSaveIfPresent(_ id: UUID) throws {
    let disk = try journal()
    let account = cloudAccount
    let username = context.account.username
    // Another admitted window may already have verified this attempt.
    guard try disk.load(account: account, signIn: username)?.id == id else { return }
    try disk.finishVerified(id, account: account, signIn: username)
  }

  private func beginSave(_ draft: CompanionNoteDraft) throws {
    try requireCurrent()
    try journal().begin(draft, account: cloudAccount, signIn: context.account.username)
  }

  private func requireCurrent() throws {
    try Task.checkCancellation()
    guard isCurrent else { throw CancellationError() }
  }

  private func connectionForRequest() async throws -> (
    AppStore, CompanionNotesClient, AccessCredential
  ) {
    try requireCurrent()
    guard let store else { throw CancellationError() }
    let current: @MainActor @Sendable () throws -> Void = { [weak self] in
      guard let self else { throw CancellationError() }
      try self.requireCurrent()
    }
    // Notes uses the normal trusted server origin. Files-specific routing cannot admit this path.
    let client = try CompanionNotesClient(
      server: context.account.server, disallowsCellular: store.browsingDisallowsCellular,
      requireCurrent: { try await current() })
    let credential = try await store.credential(context.account)
    try requireCurrent()
    return (store, client, credential)
  }
}
