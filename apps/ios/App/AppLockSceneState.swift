import Foundation

/// Scene bookkeeping only. Policy, authentication and content admission belong to the controller.
struct AppLockSceneState {
  struct ID: Hashable, Sendable {
    fileprivate let value: UUID
  }

  enum Activation: Equatable {
    case active, inactive, background
  }

  private var states: [ID: Activation] = [:]
  private(set) var revision = UUID()

  var aggregate: Activation {
    if states.values.contains(.active) { return .active }
    if states.values.contains(.inactive) { return .inactive }
    return .background
  }

  func state(of id: ID) -> Activation? { states[id] }

  mutating func register(_ state: Activation) -> ID {
    let id = ID(value: UUID())
    states[id] = state
    revision = UUID()
    return id
  }

  @discardableResult
  mutating func update(_ id: ID, to state: Activation) -> Bool {
    guard let previous = states[id], previous != state else { return false }
    states[id] = state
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
