import Foundation
import RaiunCore
import UIKit

/// The account and originating active window for one project Space sheet.
@MainActor
final class ProjectSpaceCreationAccess: Identifiable {
  let id = UUID()
  let context: AccountSearchContext
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let admission: AppLockController.Admission
  let originFolder: OrdinaryFolderDestination?
  private(set) var isOpen = true

  init(
    context: AccountSearchContext, scene: AppLockSceneState.ID, sceneRevision: UUID,
    admission: AppLockController.Admission, originFolder: OrdinaryFolderDestination?
  ) {
    self.context = context
    self.scene = scene
    self.sceneRevision = sceneRevision
    self.admission = admission
    self.originFolder = originFolder
  }

  func close() { isOpen = false }

  var scope: ProjectSpaceCreationScope {
    let account = context.account
    return ProjectSpaceCreationScope(
      accountID: account.id, server: account.server, username: account.username)
  }

  var client: ProjectSpaceCreationClient {
    let account = context.account
    return ProjectSpaceCreationClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
  }
}

@MainActor
private final class StagedProjectSpaceAttempt {
  var id: UUID?
}

extension AppStore {
  func projectSpaceCreationAccess(in scene: AppLockSceneState.ID?) -> ProjectSpaceCreationAccess? {
    guard !isUITest, let scene, let context = searchContext(),
      let revision = appLock.ownerSceneRevision(scene),
      let admission = try? appLock.captureAdmission()
    else { return nil }
    let originFolder = folderDestination()
    guard selectedSpace == nil || originFolder != nil else { return nil }
    let access = ProjectSpaceCreationAccess(
      context: context, scene: scene, sceneRevision: revision, admission: admission,
      originFolder: originFolder)
    return projectSpaceCreationIsCurrent(access) ? access : nil
  }

  func projectSpaceCreationIsCurrent(_ access: ProjectSpaceCreationAccess) -> Bool {
    access.isOpen && projectSpaceRefreshIsCurrent(access)
  }

  func projectSpaceRefreshIsCurrent(_ access: ProjectSpaceCreationAccess) -> Bool {
    let account = access.context.account
    let originIsCurrent =
      access.originFolder.map { folderDestinationIsCurrent($0) } ?? (selectedSpace == nil)
    return !isUITest && !loading && originIsCurrent && searchContextIsCurrent(access.context)
      && selectedAccount.map({
        $0.id.utf8.elementsEqual(account.id.utf8)
          && $0.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
          && $0.username.utf8.elementsEqual(account.username.utf8)
      }) == true
      && appLock.accepts(access.admission)
      && appLock.ownerSceneRevision(access.scene) == access.sceneRevision
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
  }

  func prepareProjectSpaceCreation(_ access: ProjectSpaceCreationAccess) async throws
    -> ProjectSpaceCreationSheet.Phase
  {
    let requireCurrent = projectSpaceCreationRequirement(access)
    try requireCurrent()
    let journal = AccountStorage().projectSpaceCreationJournal()
    let scope = access.scope
    if let pending = try journal.pending(for: scope) { return creationState(for: pending) }
    let credential = try await credential(access.context.account)
    try requireCurrent()
    let client = access.client
    let allowed = try await network {
      try await client.checkPermission(
        credential: credential, requireCurrent: { try await requireCurrent() })
    }
    try requireCurrent()
    if let pending = try journal.pending(for: scope) { return creationState(for: pending) }
    return allowed ? .ready : .denied
  }

  func createProjectSpace(_ name: String, access: ProjectSpaceCreationAccess) async throws
    -> ProjectSpaceCreationSheet.Phase
  {
    let requireCurrent = projectSpaceCreationRequirement(access)
    try requireCurrent()
    let journal = AccountStorage().projectSpaceCreationJournal()
    let scope = access.scope
    if let pending = try journal.pending(for: scope) { return creationState(for: pending) }
    let credential = try await credential(access.context.account)
    try requireCurrent()
    let client = access.client
    let attempt = StagedProjectSpaceAttempt()
    defer {
      if let id = attempt.id { activeProjectSpaceCreations.remove(id) }
    }
    let stage: @MainActor @Sendable (String) throws -> Void = { subject in
      try requireCurrent()
      let id = try journal.begin(scope: scope, graphUserID: subject, name: name)
      attempt.id = id
      self.activeProjectSpaceCreations.insert(id)
    }
    let acknowledge: @MainActor @Sendable (ProjectSpaceCreationReceipt) throws -> Void = {
      receipt in
      guard let id = attempt.id else { throw ProjectSpaceCreationJournalError.staleAttempt }
      // Persist a late acknowledgement to its existing account-bound attempt.
      try journal.recordAcknowledgement(receipt, for: scope, attemptID: id)
    }
    do {
      _ = try await networkMutation(
        {
          try await client.create(
            name: name, credential: credential, beforeDispatch: { try await stage($0) },
            recordAcknowledgement: { try await acknowledge($0) },
            requireCurrent: { try await requireCurrent() })
        }, onRetired: { _ in ProjectSpaceCreationError.outcomeUncertain })
    } catch {
      if let id = attempt.id {
        activeProjectSpaceCreations.remove(id)
        if (error as? ProjectSpaceCreationError) == .admissionEndedBeforeDispatch {
          try journal.clearAfterProvenNonDispatch(for: scope, attemptID: id)
        }
      }
      try requireCurrent()
      if let pending = try journal.pending(for: scope) { return creationState(for: pending) }
      if (error as? ProjectSpaceCreationError) == .permissionDenied { return .denied }
      throw error
    }
    try requireCurrent()
    guard let id = attempt.id else { throw ProjectSpaceCreationError.outcomeUncertain }
    return try await verifyProjectSpaceCreation(access, attemptID: id)
  }

  func verifyProjectSpaceCreation(_ access: ProjectSpaceCreationAccess, attemptID: UUID)
    async throws
    -> ProjectSpaceCreationSheet.Phase
  {
    let requireCurrent = projectSpaceCreationRequirement(access)
    try requireCurrent()
    let journal = AccountStorage().projectSpaceCreationJournal()
    let scope = access.scope
    guard let pending = try journal.pending(for: scope), pending.attemptID == attemptID
    else { return .unavailable }
    guard pending.canVerifyByDiscovery else { return .unconfirmed(attemptID) }
    let credential = try await credential(access.context.account)
    try requireCurrent()
    let client = access.client
    do {
      let space = try await network {
        try await journal.reconcile(
          for: scope, attemptID: pending.attemptID, client: client, credential: credential,
          requireCurrent: requireCurrent,
          didReconcile: { self.installDiscoveredProjectSpace($0, access: access) })
      }
      try requireCurrent()
      return space == nil ? .awaitingDiscovery(attemptID) : .created
    } catch {
      try requireCurrent()
      guard try journal.pending(for: scope)?.attemptID == attemptID else { return .unavailable }
      return .awaitingDiscovery(attemptID)
    }
  }

  func clearEarlierProjectSpaceWarning(_ access: ProjectSpaceCreationAccess, attemptID: UUID) throws
    -> ProjectSpaceCreationSheet.Phase
  {
    try projectSpaceCreationRequirement(access)()
    let journal = AccountStorage().projectSpaceCreationJournal()
    let scope = access.scope
    guard let pending = try journal.pending(for: scope), pending.attemptID == attemptID,
      !pending.canVerifyByDiscovery, !activeProjectSpaceCreations.contains(attemptID)
    else { return .unavailable }
    try journal.clearUnconfirmedAfterReview(for: scope, attemptID: attemptID)
    return .warningCleared
  }

  private func projectSpaceCreationRequirement(_ access: ProjectSpaceCreationAccess)
    -> @MainActor @Sendable () throws -> Void
  {
    return {
      try Task.checkCancellation()
      guard self.projectSpaceCreationIsCurrent(access) else { throw CancellationError() }
    }
  }

  private func creationState(for pending: PendingProjectSpaceCreation)
    -> ProjectSpaceCreationSheet.Phase
  {
    if activeProjectSpaceCreations.contains(pending.attemptID) { return .anotherWindow }
    return pending.canVerifyByDiscovery
      ? .awaitingDiscovery(pending.attemptID)
      : .unconfirmed(pending.attemptID)
  }
}
