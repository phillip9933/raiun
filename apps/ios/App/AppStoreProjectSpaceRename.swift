import Foundation
import RaiunCore
import UIKit

enum ProjectSpaceRenameAccessError: Error { case unavailable }

@MainActor
final class ProjectSpaceRenameAccess: Identifiable {
  let id = UUID()
  let session: AccountSearchContext
  let space: CloudSpace
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let admission: AppLockController.Admission
  private(set) var isOpen = true
  private(set) var attemptStarted = false

  init(
    session: AccountSearchContext, space: CloudSpace, scene: AppLockSceneState.ID,
    sceneRevision: UUID, admission: AppLockController.Admission
  ) {
    self.session = session
    self.space = space
    self.scene = scene
    self.sceneRevision = sceneRevision
    self.admission = admission
  }

  func beginAttempt() -> Bool {
    guard isOpen, !attemptStarted else { return false }
    attemptStarted = true
    return true
  }

  func close() { isOpen = false }
}

extension AppStore {
  /// Captures the exact account and project Space represented by a Space-row action.
  func projectSpaceRenameAccess(
    for space: CloudSpace, in scene: AppLockSceneState.ID?
  ) -> ProjectSpaceRenameAccess? {
    guard !isUITest, space.isProject == true, let scene,
      let session = searchContext(), spaces.contains(where: { Self.sameRenameSpace($0, space) }),
      let sceneRevision = appLock.ownerSceneRevision(scene),
      let admission = try? appLock.captureAdmission()
    else { return nil }
    let access = ProjectSpaceRenameAccess(
      session: session, space: space, scene: scene, sceneRevision: sceneRevision,
      admission: admission)
    return projectSpaceRenameIsCurrent(access) ? access : nil
  }

  func projectSpaceRenameIsCurrent(_ access: ProjectSpaceRenameAccess) -> Bool {
    let account = access.session.account
    return access.isOpen && !loading && searchContextIsCurrent(access.session)
      && selectedAccount.map({ Self.sameRenameAccount($0, account) }) == true
      && accounts.contains(where: { Self.sameRenameAccount($0, account) })
      && access.space.isProject == true
      && spaces.contains(where: { Self.sameRenameSpace($0, access.space) })
      && appLock.accepts(access.admission)
      && appLock.ownerSceneRevision(access.scene) == access.sceneRevision
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
  }

  func renameProjectSpace(to proposedName: String, access: ProjectSpaceRenameAccess) async throws {
    guard access.beginAttempt() else { throw ProjectSpaceRenameAccessError.unavailable }
    defer { access.close() }
    let requireCurrent: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard self.projectSpaceRenameIsCurrent(access) else { throw CancellationError() }
    }
    try requireCurrent()
    let account = access.session.account
    let space = access.space
    let operationKey = [Data(account.id.utf8), Data(space.id.utf8)]
    guard activeProjectSpaceRenames.insert(operationKey).inserted else {
      throw ProjectSpaceRenameAccessError.unavailable
    }
    defer { activeProjectSpaceRenames.remove(operationKey) }
    let expectedName: String
    do { expectedName = try ProjectSpaceCreationClient.normalizedName(proposedName) } catch {
      throw ProjectSpaceRenameError.invalidName
    }
    let credential = try await credential(account)
    try requireCurrent()
    let client = ProjectSpaceRenameClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    let updated = try await networkMutation(
      {
        try await client.rename(
          space, to: proposedName, credential: credential,
          requireCurrent: { try await requireCurrent() })
      }, onRetired: { _ in ProjectSpaceRenameError.outcomeUncertain })
    try requireCurrent()
    guard Self.sameRenameIdentity(updated, space),
      updated.name.utf8.elementsEqual(expectedName.utf8)
    else {
      throw ProjectSpaceRenameError.outcomeUncertain
    }
    guard installVerifiedProjectSpaceRename(updated, replacing: space) else {
      throw ProjectSpaceRenameError.outcomeUncertain
    }
  }

  private static func sameRenameSpace(_ lhs: CloudSpace, _ rhs: CloudSpace) -> Bool {
    sameRenameIdentity(lhs, rhs) && lhs.name.utf8.elementsEqual(rhs.name.utf8)
  }

  private static func sameRenameIdentity(_ lhs: CloudSpace, _ rhs: CloudSpace) -> Bool {
    lhs.isProject == true && rhs.isProject == true && lhs.id.utf8.elementsEqual(rhs.id.utf8)
      && lhs.rootItemID.utf8.elementsEqual(rhs.rootItemID.utf8)
      && lhs.davRoot.absoluteString.utf8.elementsEqual(rhs.davRoot.absoluteString.utf8)
  }

  private static func sameRenameAccount(_ lhs: SavedAccount, _ rhs: SavedAccount) -> Bool {
    lhs.id.utf8.elementsEqual(rhs.id.utf8)
      && lhs.server.absoluteString.utf8.elementsEqual(rhs.server.absoluteString.utf8)
      && lhs.username.utf8.elementsEqual(rhs.username.utf8)
      && lhs.displayName.utf8.elementsEqual(rhs.displayName.utf8)
  }
}
