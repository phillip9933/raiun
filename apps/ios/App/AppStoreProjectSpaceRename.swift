import Foundation
import RaiunCore
import UIKit

enum ProjectSpaceEditAccessError: Error { case unavailable }

enum ProjectSpaceEditField: Equatable, Sendable {
  case name, description, quota

  func value(in space: CloudSpace) -> String {
    switch self {
    case .name: space.name
    case .description: space.presentation?.description ?? ""
    case .quota: space.presentation?.totalBytes.map { String($0) } ?? ""
    }
  }

  func normalized(_ value: String) throws -> String {
    switch self {
    case .name:
      do { return try ProjectSpaceCreationClient.normalizedName(value) } catch {
        throw ProjectSpaceRenameError.invalidName
      }
    case .description: return try ProjectSpaceRenameClient.normalizedDescription(value)
    case .quota:
      guard let bytes = Int64(value), bytes > 0 else { throw ProjectSpaceRenameError.invalidQuota }
      return String(bytes)
    }
  }
}

@MainActor
final class ProjectSpaceEditAccess: Identifiable {
  let id = UUID()
  let session: AccountSearchContext
  let space: CloudSpace
  let field: ProjectSpaceEditField
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let admission: AppLockController.Admission
  private(set) var isOpen = true
  private(set) var attemptStarted = false

  init(
    session: AccountSearchContext, space: CloudSpace, field: ProjectSpaceEditField,
    scene: AppLockSceneState.ID,
    sceneRevision: UUID, admission: AppLockController.Admission
  ) {
    self.session = session
    self.space = space
    self.field = field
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
  func projectSpaceEditAccess(
    for space: CloudSpace, field: ProjectSpaceEditField, in scene: AppLockSceneState.ID?
  ) -> ProjectSpaceEditAccess? {
    guard !isUITest, space.isProject == true, let scene,
      field != .quota || space.presentation?.totalBytes != nil,
      let session = searchContext(),
      spaces.contains(where: { Self.sameEditableSpace($0, space, field: field) }),
      let sceneRevision = appLock.ownerSceneRevision(scene),
      let admission = try? appLock.captureAdmission()
    else { return nil }
    let access = ProjectSpaceEditAccess(
      session: session, space: space, field: field, scene: scene, sceneRevision: sceneRevision,
      admission: admission)
    return projectSpaceEditIsCurrent(access) ? access : nil
  }

  func projectSpaceEditIsCurrent(_ access: ProjectSpaceEditAccess) -> Bool {
    let account = access.session.account
    return access.isOpen && !loading && searchContextIsCurrent(access.session)
      && selectedAccount.map({ Self.sameAccountIdentity($0, account) }) == true
      && accounts.contains(where: { Self.sameAccountIdentity($0, account) })
      && access.space.isProject == true
      && spaces.contains(where: { Self.sameEditableSpace($0, access.space, field: access.field) })
      && appLock.accepts(access.admission)
      && appLock.ownerSceneRevision(access.scene) == access.sceneRevision
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
  }

  func editProjectSpace(to proposedValue: String, access: ProjectSpaceEditAccess) async throws {
    guard access.beginAttempt() else { throw ProjectSpaceEditAccessError.unavailable }
    defer { access.close() }
    let requireCurrent: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard self.projectSpaceEditIsCurrent(access) else { throw CancellationError() }
    }
    try requireCurrent()
    let account = access.session.account
    let space = access.space
    let operationKey = [Data(account.id.utf8), Data(space.id.utf8)]
    guard activeProjectSpaceEdits.insert(operationKey).inserted else {
      throw ProjectSpaceEditAccessError.unavailable
    }
    defer { activeProjectSpaceEdits.remove(operationKey) }
    let field = access.field
    let expectedValue = try field.normalized(proposedValue)
    let credential = try await credential(account)
    try requireCurrent()
    let client = ProjectSpaceRenameClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    let updated = try await networkMutation(
      {
        switch field {
        case .name:
          return try await client.rename(
            space, to: expectedValue, credential: credential,
            requireCurrent: { try await requireCurrent() })
        case .description:
          return try await client.updateDescription(
            space, to: expectedValue, credential: credential,
            requireCurrent: { try await requireCurrent() })
        case .quota:
          guard let quotaBytes = Int64(expectedValue) else {
            throw ProjectSpaceRenameError.invalidQuota
          }
          return try await client.updateQuota(
            space, to: quotaBytes, credential: credential,
            requireCurrent: { try await requireCurrent() })
        }
      }, onRetired: { _ in ProjectSpaceRenameError.outcomeUncertain })
    try requireCurrent()
    guard Self.sameSpaceIdentity(updated, space),
      field.value(in: updated).utf8.elementsEqual(expectedValue.utf8)
    else {
      throw ProjectSpaceRenameError.outcomeUncertain
    }
    guard installVerifiedProjectSpaceEdit(updated, replacing: space, field: field) else {
      throw ProjectSpaceRenameError.outcomeUncertain
    }
  }

  private static func sameEditableSpace(
    _ lhs: CloudSpace, _ rhs: CloudSpace, field: ProjectSpaceEditField
  ) -> Bool {
    sameSpaceIdentity(lhs, rhs) && lhs.name.utf8.elementsEqual(rhs.name.utf8)
      && field.value(in: lhs).utf8.elementsEqual(field.value(in: rhs).utf8)
  }

  private static func sameSpaceIdentity(_ lhs: CloudSpace, _ rhs: CloudSpace) -> Bool {
    lhs.isProject == true && rhs.isProject == true && lhs.id.utf8.elementsEqual(rhs.id.utf8)
      && lhs.rootItemID.utf8.elementsEqual(rhs.rootItemID.utf8)
      && lhs.davRoot.absoluteString.utf8.elementsEqual(rhs.davRoot.absoluteString.utf8)
  }

  private static func sameAccountIdentity(_ lhs: SavedAccount, _ rhs: SavedAccount) -> Bool {
    lhs.id.utf8.elementsEqual(rhs.id.utf8)
      && lhs.server.absoluteString.utf8.elementsEqual(rhs.server.absoluteString.utf8)
      && lhs.username.utf8.elementsEqual(rhs.username.utf8)
      && lhs.displayName.utf8.elementsEqual(rhs.displayName.utf8)
  }
}
