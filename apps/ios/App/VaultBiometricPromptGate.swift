import Foundation

/// One-use lifecycle gate for a user-started vault Keychain prompt.
/// App Lock, account and live vault proof checks remain the caller's responsibility.
@MainActor
final class VaultBiometricPromptGate {
  enum SceneState: Equatable {
    case active, inactive, background
  }

  struct Request: Equatable {
    let id: UUID
    let presentationID: UUID
    let ownerScene: AppLockSceneState.ID
  }

  private enum Lifecycle: Equatable {
    case active, inactive, resumed
  }

  private struct Pending {
    let request: Request
    var lifecycle: Lifecycle
  }

  private var pending: Pending?

  func begin(
    presentationID: UUID, ownerScene: AppLockSceneState.ID, ownerState: SceneState
  ) -> Request? {
    guard pending == nil, ownerState == .active else { return nil }
    let request = Request(id: UUID(), presentationID: presentationID, ownerScene: ownerScene)
    pending = Pending(request: request, lifecycle: .active)
    return request
  }

  /// Records native lifecycle events. Any event from another scene ends this request.
  func sceneChanged(_ state: SceneState, in scene: AppLockSceneState.ID) {
    guard var current = pending else { return }
    guard scene == current.request.ownerScene else {
      pending = nil
      return
    }

    switch (current.lifecycle, state) {
    case (.active, .active), (.inactive, .inactive), (.resumed, .active):
      return
    case (.active, .inactive):
      current.lifecycle = .inactive
    case (.inactive, .active):
      current.lifecycle = .resumed
    case (.active, .background), (.inactive, .background), (.resumed, .inactive),
      (.resumed, .background):
      pending = nil
      return
    }
    pending = current
  }

  func cancel(_ request: Request) {
    guard pending?.request.id == request.id else { return }
    pending = nil
  }

  func isPending(_ request: Request) -> Bool {
    pending?.request == request
  }

  /// Consumes the request synchronously before the caller uses any returned key material.
  /// The closure is intentionally synchronous, so the permit cannot span an `await`.
  func consume<Value>(
    _ request: Request, presentationID: UUID, ownerScene: AppLockSceneState.ID,
    ownerIsActive: Bool, perform: () throws -> Value
  ) rethrows -> Value? {
    guard let current = pending, current.request.id == request.id else { return nil }
    guard current.request == request, current.request.presentationID == presentationID,
      current.request.ownerScene == ownerScene,
      current.lifecycle == .active || current.lifecycle == .resumed,
      ownerIsActive
    else {
      pending = nil
      return nil
    }
    pending = nil
    return try perform()
  }
}
