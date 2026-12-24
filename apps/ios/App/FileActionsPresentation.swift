import Foundation
import RaiunCore

/// A browser snapshot identifies a target for presentation. Services recheck admission.
struct FileActionsTarget: Identifiable, Sendable {
  let id = UUID()
  let session: AccountSearchContext
  let space: CloudSpace
  let folder: URL?
  let item: CloudItem

  @MainActor
  func isCurrent(in store: AppStore, allowLoading: Bool = false) -> Bool {
    (allowLoading || !store.loading) && store.searchContextIsCurrent(session)
      && store.selectedAccount.map({ Self.sameAccount($0, session.account) }) == true
      && store.accounts.contains(where: { Self.sameAccount($0, session.account) })
      && store.selectedSpace.map({ Self.sameSpace($0, space) }) == true
      && store.spaces.contains(where: { Self.sameSpace($0, space) })
      && Self.bytes(store.folder?.absoluteString) == Self.bytes(folder?.absoluteString)
      && store.items.contains(where: { matches($0) })
  }

  func matches(_ value: CloudItem) -> Bool {
    value == item && Self.bytes(value.id) == Self.bytes(item.id)
      && Self.bytes(value.name) == Self.bytes(item.name)
      && Self.bytes(value.url.absoluteString) == Self.bytes(item.url.absoluteString)
      && Self.bytes(value.etag) == Self.bytes(item.etag)
      && Self.bytes(value.permissions) == Self.bytes(item.permissions)
  }

  private static func bytes(_ value: String?) -> Data? { value.map { Data($0.utf8) } }

  private static func sameAccount(_ lhs: SavedAccount, _ rhs: SavedAccount) -> Bool {
    lhs == rhs && bytes(lhs.id) == bytes(rhs.id)
      && bytes(lhs.server.absoluteString) == bytes(rhs.server.absoluteString)
      && bytes(lhs.username) == bytes(rhs.username)
      && bytes(lhs.displayName) == bytes(rhs.displayName)
  }

  private static func sameSpace(_ lhs: CloudSpace, _ rhs: CloudSpace) -> Bool {
    lhs == rhs && bytes(lhs.id) == bytes(rhs.id) && bytes(lhs.name) == bytes(rhs.name)
      && bytes(lhs.rootItemID) == bytes(rhs.rootItemID)
      && bytes(lhs.davRoot.absoluteString) == bytes(rhs.davRoot.absoluteString)
  }
}

struct FileActionsPresentation {
  private(set) var target: FileActionsTarget?
  private var selection: (target: FileActionsTarget, action: @MainActor () -> Void)?

  @MainActor
  func isCurrent(in store: AppStore, active: Bool) -> Bool {
    active && target?.isCurrent(in: store) == true
  }

  @MainActor
  @discardableResult
  mutating func open(_ item: CloudItem, in store: AppStore, active: Bool) -> Bool {
    guard target == nil, selection == nil, active, let session = store.searchContext(),
      let space = store.selectedSpace
    else { return false }
    let snapshot = FileActionsTarget(
      session: session, space: space, folder: store.folder, item: item)
    guard snapshot.isCurrent(in: store) else { return false }
    target = snapshot
    return true
  }

  mutating func dismiss(_ id: UUID) {
    if target?.id == id { target = nil }
  }

  mutating func dismiss() {
    target = nil
    selection = nil
  }

  @MainActor
  mutating func select(
    _ id: UUID, in store: AppStore, active: Bool, action: @escaping @MainActor () -> Void
  ) {
    guard let target, consume(id, in: store, active: active) else { return }
    selection = (target, action)
  }

  @MainActor
  mutating func takeSelection(in store: AppStore, active: Bool) -> (@MainActor () -> Void)? {
    let selected = selection
    selection = nil
    guard active, let selected, selected.target.isCurrent(in: store) else { return nil }
    return selected.action
  }

  @MainActor
  mutating func consume(_ id: UUID, in store: AppStore, active: Bool) -> Bool {
    guard target?.id == id else { return false }
    let current = isCurrent(in: store, active: active)
    target = nil
    return current
  }
}
