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

/// Dialogs require a real Text label; context menus retain their existing icons.
@MainActor
struct FileActionButton: View {
  let title: LocalizedStringKey
  let systemImage: String
  var role: ButtonRole? = nil
  var textOnly = false
  var inline = false
  var identifier: String? = nil
  var beforeAction: @MainActor () -> Bool = { true }
  let action: @MainActor () -> Void

  var body: some View {
    if textOnly {
      let button = Button(title, role: role) { select() }
      if let identifier {
        button.accessibilityIdentifier(identifier)
      } else {
        button
      }
    } else {
      let button = Button(role: role) {
        select()
      } label: {
        if inline {
          Label(title, systemImage: systemImage)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        } else {
          Label(title, systemImage: systemImage)
        }
      }
      if let identifier {
        button.accessibilityIdentifier(identifier)
      } else {
        button
      }
    }
  }

  private func select() {
    guard beforeAction() else { return }
    action()
  }
}

@MainActor
struct FavoritesFileActions: View {
  let item: CloudItem
  @ObservedObject var model: FavoritesModel
  var textOnly = false
  var inline = false
  var beforeAction: @MainActor () -> Bool = { true }
  var isCurrent: @MainActor () -> Bool = { true }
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
    FileActionButton(
      title: desired ? "Add to Favorites" : "Remove from Favorites",
      systemImage: desired ? "star" : "star.slash", textOnly: textOnly, inline: inline,
      beforeAction: beforeAction
    ) {
      guard let context = store.searchContext() else { return }
      Task {
        guard isCurrent() else { return }
        await store.setFavorite(desired, item: item, context: context)
      }
    }
    .disabled(
      model.busy || store.isUITest || store.loading || store.recoveryRequired
        || store.recoveryInProgress)
  }
}
