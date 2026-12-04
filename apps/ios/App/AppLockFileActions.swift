import Foundation
import RaiunCore
import SwiftUI

/// A transient presentation target. Service operations still enforce their own admission.
struct AppLockFileActionTarget: Identifiable, Sendable {
  let id = UUID()
  let account: SavedAccount
  let space: CloudSpace
  let folder: URL?
  let item: CloudItem
  let generation: UUID
  private let admission: AppLockController.Admission

  @MainActor
  init?(item: CloudItem, store: AppStore, active: Bool) {
    guard active, store.appLock.confirmedSettings?.enabled == true,
      let account = store.selectedAccount, let space = store.selectedSpace,
      let admission = try? store.appLock.captureAdmission()
    else { return nil }
    self.account = account
    self.space = space
    folder = store.folder
    self.item = item
    generation = store.contextGeneration
    self.admission = admission
    guard isCurrent(in: store, active: active) else { return nil }
  }

  @MainActor
  func isCurrent(in store: AppStore, active: Bool) -> Bool {
    guard active, store.appLock.confirmedSettings?.enabled == true,
      store.appLock.accepts(admission), !store.loading,
      !store.recoveryRequired, !store.recoveryInProgress,
      let account = store.selectedAccount, let space = store.selectedSpace
    else { return false }
    return matches(
      account: account, space: space, folder: store.folder, item: item,
      generation: store.contextGeneration)
      && store.accounts.contains(where: { Self.same($0, self.account) })
      && store.spaces.contains(where: { Self.same($0, self.space) })
      && store.items.contains(where: { matches($0) })
  }

  func matches(_ item: CloudItem) -> Bool { Self.same(item, self.item) }

  /// Comparison alone is not authorization; isCurrent also checks the captured permit.
  func matches(
    account: SavedAccount, space: CloudSpace, folder: URL?, item: CloudItem, generation: UUID
  ) -> Bool {
    generation == self.generation && Self.same(account, self.account)
      && Self.same(space, self.space) && Self.same(item, self.item)
      && folder.map({ Data($0.absoluteString.utf8) })
        == self.folder.map({ Data($0.absoluteString.utf8) })
  }

  private static func same<Value: Encodable>(_ lhs: Value, _ rhs: Value) -> Bool {
    // Include every account binding field and preserve opaque Unicode spellings.
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    guard let left = try? encoder.encode(lhs), let right = try? encoder.encode(rhs) else {
      return false
    }
    return left == right
  }
}

@MainActor
struct AppLockFileActions {
  private(set) var target: AppLockFileActionTarget?

  @discardableResult
  mutating func open(_ item: CloudItem, in store: AppStore, active: Bool) -> Bool {
    target = AppLockFileActionTarget(item: item, store: store, active: active)
    return target != nil
  }

  mutating func consume(_ id: UUID, in store: AppStore, active: Bool) -> Bool {
    guard let target, target.id == id else { return false }
    self.target = nil
    return target.isCurrent(in: store, active: active)
  }

  mutating func dismiss(_ id: UUID) {
    if target?.id == id { target = nil }
  }

  mutating func clear() { target = nil }
}

@MainActor
struct AppLockFileActionsInvalidation: ViewModifier {
  @ObservedObject var access: AppLockController
  @Binding var actions: AppLockFileActions
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase

  func body(content: Content) -> some View {
    content
      .onChange(of: access.presentationIdentity) { _, _ in actions.clear() }
      .onChange(of: scenePhase) { _, phase in if phase != .active { actions.clear() } }
      .onChange(of: actions.target?.isCurrent(in: store, active: scenePhase == .active) == true) {
        _, current in if !current { actions.clear() }
      }
      .onDisappear { actions.clear() }
  }
}

/// Native buttons share the existing action handlers in context and in-root presentations.
@MainActor
struct AppLockFileActionButton: View {
  let title: String
  let systemImage: String
  var role: ButtonRole? = nil
  var inline = false
  var beforeAction: @MainActor () -> Bool = { true }
  let action: @MainActor () -> Void

  var body: some View {
    Button(role: role) {
      guard beforeAction() else { return }
      action()
    } label: {
      if inline {
        Label(LocalizedStringKey(title), systemImage: systemImage)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      } else {
        Label(LocalizedStringKey(title), systemImage: systemImage)
      }
    }
  }
}
