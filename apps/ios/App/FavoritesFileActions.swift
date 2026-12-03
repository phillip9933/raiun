import RaiunCore
import SwiftUI

struct FavoritesToolbarButton: View {
  @ObservedObject var model: FavoritesModel
  let open: () -> Void
  @EnvironmentObject private var store: AppStore

  var body: some View {
    Button(action: open) { Label("Favorites", systemImage: "star") }
      .disabled(model.busy || store.loading || store.recoveryRequired || store.recoveryInProgress)
      .accessibilityIdentifier("files.favorites")
  }
}

struct FavoritesFileActions: View {
  let item: CloudItem
  @ObservedObject var model: FavoritesModel
  @EnvironmentObject private var store: AppStore

  var body: some View {
    if !item.isFolder, !item.isEncryptedBoundary,
      let account = store.selectedAccount, let space = store.selectedSpace
    {
      let membership = model.membership(item: item, space: space, account: account)
      if membership != true { action(true) }
      if membership != false { action(false) }
    }
  }

  private func action(_ desired: Bool) -> some View {
    Button(
      desired ? "Add to Favorites" : "Remove from Favorites",
      systemImage: desired ? "star" : "star.slash"
    ) {
      guard let context = store.searchContext() else { return }
      Task { await store.setFavorite(desired, item: item, context: context) }
    }
    .disabled(
      model.busy || store.isUITest || store.loading || store.recoveryRequired
        || store.recoveryInProgress)
  }
}
