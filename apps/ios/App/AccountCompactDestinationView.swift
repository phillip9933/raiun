import Foundation
import SwiftUI

/// Supplies the single navigation stack for account tabs. Child root mode omits
/// sheet Close controls. Navigation chrome belongs on this stack, not its children.
struct AccountCompactDestinationView: View {
  let destination: CompactTabDestination
  let onLocated: () -> Void
  let onOpenRecent: @MainActor (RecentFileOpenRequest) -> Void
  @EnvironmentObject private var store: AppStore

  var body: some View {
    AccountCompactDestinationHost(
      destination: destination, access: store.appLock, onLocated: onLocated,
      onOpenRecent: onOpenRecent)
  }
}

private struct AccountCompactDestinationHost: View {
  let destination: CompactTabDestination
  @ObservedObject var access: AppLockController
  let onLocated: () -> Void
  let onOpenRecent: @MainActor (RecentFileOpenRequest) -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.raiunCompactNavigationMenu) private var openMenu
  @State private var visible = false
  @State private var owned: OwnedContext?

  private struct Owner: Equatable {
    let destination: CompactTabDestination
    let account: SavedAccount
    let accountID: Data
    let server: Data
    let generation: UUID
    let epoch: UUID
    let scene: AppLockSceneState.ID
    let sceneRevision: UUID
  }

  private struct OwnedContext {
    let owner: Owner
    let context: AccountSearchContext
    let admission: AppLockController.Admission
  }

  private var currentOwner: Owner? {
    guard destination == .recents || destination == .favorites || destination == .shares,
      visible, scenePhase == .active, access.contentIsReady, store.contentIsReady, !store.loading,
      !store.recoveryRequired, !store.recoveryInProgress,
      let sceneID, let sceneRevision = access.ownerSceneRevision(sceneID),
      let account = store.selectedAccount, store.accounts.contains(account)
    else { return nil }
    return Owner(
      destination: destination, account: account, accountID: Data(account.id.utf8),
      server: Data(account.server.absoluteString.utf8), generation: store.contextGeneration,
      epoch: access.presentationIdentity, scene: sceneID, sceneRevision: sceneRevision)
  }

  var body: some View {
    let owner = currentOwner
    NavigationStack {
      Group {
        if let owned, owned.owner == owner, access.accepts(owned.admission),
          store.searchContextIsCurrent(owned.context)
        {
          accountContent(owned.context)
            .id(owned.context.id)
        } else {
          ContentUnavailableView(destination.title, systemImage: destination.systemImage)
            .navigationTitle(destination.title)
        }
      }
      .modifier(RaiunDrawerEdgeSwipe(open: openMenu))
      .toolbar {
        if let openMenu {
          ToolbarItem(placement: .topBarLeading) {
            Button("Menu", systemImage: "line.3.horizontal") {
              guard scenePhase == .active else { return }
              openMenu()
            }
            .accessibilityIdentifier("navigation.menu")
          }
        }
      }
      .modifier(RaiunDestinationBarAppearance(enabled: openMenu != nil))
    }
    .onAppear { visible = true }
    .onChange(of: owner, initial: true) { _, owner in capture(owner) }
    .onDisappear {
      visible = false
      owned = nil
    }
  }

  @ViewBuilder private func accountContent(_ context: AccountSearchContext) -> some View {
    switch destination {
    case .recents:
      RecentsView(
        context: context, showsClose: false, onOpen: onOpenRecent, onLocated: onLocated)
    case .favorites:
      FavoritesView(context: context, showsClose: false, onLocated: onLocated)
    case .shares:
      AccountSharesRoot(context: context, onLocated: onLocated)
    default:
      EmptyView()
    }
  }

  private func capture(_ owner: Owner?) {
    guard let owner, owner == currentOwner else {
      owned = nil
      return
    }
    if let owned, owned.owner == owner, access.accepts(owned.admission),
      store.searchContextIsCurrent(owned.context)
    {
      return
    }
    owned = nil
    guard let admission = try? access.captureAdmission(),
      let context = store.searchContext(), context.account == owner.account,
      context.generation == owner.generation, owner == currentOwner,
      access.accepts(admission)
    else { return }
    owned = OwnedContext(owner: owner, context: context, admission: admission)
  }
}
