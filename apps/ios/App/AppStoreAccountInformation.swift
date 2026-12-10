import Foundation
import RaiunCore

enum AccountInformationPhotoChange: Sendable {
  case replace(Data)
  case remove
}

extension AppStore {
  func accountInformationIsCurrent(_ context: AccountSearchContext, in scene: AppLockSceneState.ID)
    -> Bool
  {
    !isUITest && searchContextIsCurrent(context) && appLock.ownerSceneRevision(scene) != nil
      && selectedAccount?.id.utf8.elementsEqual(context.account.id.utf8) == true
      && selectedAccount?.server.absoluteString.utf8.elementsEqual(
        context.account.server.absoluteString.utf8) == true
  }

  func accountInformation(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID
  ) async throws -> AccountInformation {
    try Task.checkCancellation()
    let admission = try appLock.captureAdmission()
    try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
    let authorization = try await credential(context.account)
    try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
    let client = AccountInformationClient(server: context.account.server)
    let profile = try await checkedSearchResult(context: context) {
      try await self.requireAccountInformation(
        context, in: scene, revision: revision, admission: admission)
      return try await client.read(credential: authorization)
    }
    try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
    return profile
  }

  func accountInformationPhoto(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID
  ) async throws -> AccountInformationPhoto? {
    let admission = try appLock.captureAdmission()
    try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
    let authorization = try await credential(context.account)
    try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
    let client = AccountInformationClient(server: context.account.server)
    let photo: AccountInformationPhoto? = try await checkedSearchResult(context: context) {
      let data = try await client.readPhoto(credential: authorization) {
        try await self.requireAccountInformation(
          context, in: scene, revision: revision, admission: admission)
      }
      guard let data else { return nil }
      try await self.requireAccountInformation(
        context, in: scene, revision: revision, admission: admission)
      let worker = Task.detached { try AccountInformationPhoto.render(data) }
      return try await withTaskCancellationHandler {
        try await worker.value
      } onCancel: {
        worker.cancel()
      }
    }
    try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
    return photo
  }

  func changeAccountInformationPhoto(
    _ change: AccountInformationPhotoChange, context: AccountSearchContext,
    in scene: AppLockSceneState.ID, revision: UUID
  ) async throws {
    let admission = try appLock.captureAdmission()
    try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
    guard !accountPhotoMutationInProgress else { throw PhotoMutationError.inProgress }
    accountPhotoMutationInProgress = true
    defer { accountPhotoMutationInProgress = false }

    let authorization = try await credential(context.account)
    try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
    let client = AccountInformationClient(server: context.account.server)
    let authority: @Sendable () async throws -> Void = {
      try await self.requireAccountInformation(
        context, in: scene, revision: revision, admission: admission)
    }
    do {
      try await networkMutation(
        {
          switch change {
          case .replace(let jpeg):
            try await client.uploadPhoto(
              jpeg: jpeg, credential: authorization, authority: authority)
          case .remove:
            try await client.removePhoto(credential: authorization, authority: authority)
          }
        }, onRetired: { _ in PhotoMutationError.uncertainOutcome })
    } catch let error as PhotoMutationError where error == .uncertainOutcome {
      try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
      accountPhotoRevision = UUID()
      throw error
    }
    try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
    accountPhotoRevision = UUID()
  }

  private func requireAccountInformation(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID,
    admission: AppLockController.Admission
  ) throws {
    try Task.checkCancellation()
    try appLock.require(admission)
    guard accountInformationIsCurrent(context, in: scene),
      appLock.ownerSceneRevision(scene) == revision
    else { throw CancellationError() }
  }
}
