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

typealias FileActionDispatch = @MainActor (@escaping @MainActor () -> Void) -> Void

@MainActor
struct FileActionButton: View {
  let title: LocalizedStringKey
  let systemImage: String
  var role: ButtonRole? = nil
  var identifier: String? = nil
  let dispatch: FileActionDispatch
  let action: @MainActor () -> Void

  var body: some View {
    let button = Button(role: role) {
      dispatch(action)
    } label: {
      Label(title, systemImage: systemImage)
    }
    if let identifier {
      button.accessibilityIdentifier(identifier)
    } else {
      button
    }
  }
}

@MainActor
struct FileActionsSheet<Actions: View>: View {
  let itemName: String
  let cancel: () -> Void
  @ViewBuilder let actions: () -> Actions

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 4) {
          Text(verbatim: itemName)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
          actions()
            .buttonStyle(FileActionRowStyle())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
      }
      .accessibilityIdentifier("files.actions.options")
      .navigationTitle("Actions")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel, action: cancel)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("files.actions.cancel")
        }
      }
      .accessibilityAction(.escape) { cancel() }
    }
  }
}

private struct FileActionRowStyle: ButtonStyle {
  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .contentShape(Rectangle())
      .opacity(configuration.isPressed ? 0.65 : 1)
  }
}

struct FavoritesFileActions: View {
  let item: CloudItem
  @ObservedObject var model: FavoritesModel
  let dispatch: FileActionDispatch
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
      systemImage: desired ? "star" : "star.slash", dispatch: dispatch
    ) {
      guard let context = store.searchContext() else { return }
      Task { await store.setFavorite(desired, item: item, context: context) }
    }
    .disabled(
      model.busy || store.isUITest || store.loading || store.recoveryRequired
        || store.recoveryInProgress)
  }
}
