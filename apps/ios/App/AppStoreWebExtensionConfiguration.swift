import Foundation
import RaiunCore

extension AppStore {
  func webExtensionConfiguration(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID
  ) async throws -> Data {
    try await readWebExtensionDiscovery(context, in: scene) {
      try await $0.read(disallowsCellular: $1, requireCurrent: $2)
    }
  }

  func documentWorkflowReady(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID
  ) async throws -> Bool {
    try await readWebExtensionDiscovery(context, in: scene) {
      try await $0.workflowIsReady(disallowsCellular: $1, requireCurrent: $2)
    }
  }

  private func readWebExtensionDiscovery<Value: Sendable>(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID,
    operation: (WebExtensionConfigurationClient, Bool, @escaping @Sendable () async throws -> Void)
      async throws -> Value
  ) async throws -> Value {
    guard serverConnectionIsCurrent(context, in: scene),
      let sceneRevision = appLock.ownerSceneRevision(scene)
    else { throw CancellationError() }
    let admission = try appLock.captureAdmission()
    let connectionRevision = browsingConnectionRevision
    let signInRevision = browserSignInRevision
    let requireCurrent: @MainActor @Sendable () throws -> Void = { [weak self] in
      try Task.checkCancellation()
      guard let self, self.appLock.accepts(admission),
        self.serverConnectionIsCurrent(context, in: scene),
        self.appLock.ownerSceneRevision(scene) == sceneRevision,
        self.browsingConnectionRevision == connectionRevision,
        self.browserSignInRevision == signInRevision
      else { throw CancellationError() }
    }

    // This public read uses the account server's normal HTTPS route, with no client identity.
    let client = try WebExtensionConfigurationClient(server: context.account.server)
    do {
      let result = try await operation(client, browsingDisallowsCellular) {
        try await requireCurrent()
      }
      try requireCurrent()
      return result
    } catch {
      try requireCurrent()
      throw error
    }
  }
}
