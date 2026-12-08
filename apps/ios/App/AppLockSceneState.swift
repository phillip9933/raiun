import Foundation

/// Scene bookkeeping only. Policy, authentication and content admission belong to the controller.
struct AppLockSceneState {
  struct ID: Hashable, Sendable {
    fileprivate let value: UUID
  }

  enum Activation: Equatable {
    case active, inactive, background
  }

  private struct Scene {
    let activation: Activation
    let revision = UUID()
  }

  private var states: [ID: Scene] = [:]
  private(set) var revision = UUID()

  var aggregate: Activation {
    if states.values.contains(where: { $0.activation == .active }) { return .active }
    if states.values.contains(where: { $0.activation == .inactive }) { return .inactive }
    return .background
  }

  func state(of id: ID) -> Activation? { states[id]?.activation }

  func activeRevision(of id: ID) -> UUID? {
    guard let scene = states[id], scene.activation == .active else { return nil }
    return scene.revision
  }

  mutating func register(_ state: Activation) -> ID {
    let id = ID(value: UUID())
    states[id] = Scene(activation: state)
    revision = UUID()
    return id
  }

  @discardableResult
  mutating func update(_ id: ID, to state: Activation) -> Bool {
    guard let previous = states[id], previous.activation != state else { return false }
    states[id] = Scene(activation: state)
    revision = UUID()
    return true
  }

  @discardableResult
  mutating func remove(_ id: ID) -> Bool {
    guard states.removeValue(forKey: id) != nil else { return false }
    revision = UUID()
    return true
  }
}
