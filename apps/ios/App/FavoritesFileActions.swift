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
  var inline = false
  var identifier: String? = nil
  let dispatch: FileActionDispatch
  let action: @MainActor () -> Void

  var body: some View {
    let button = Button(role: role) {
      dispatch(action)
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

enum FileActionsPresentationStyle {
  case sheet
  case compactPanel
}

@MainActor
struct CompactFileActivationStyle: PrimitiveButtonStyle {
  let openActions: () -> Void

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .contentShape(Rectangle())
      .gesture(
        LongPressGesture().exclusively(before: TapGesture()).onEnded { gesture in
          switch gesture {
          case .first: openActions()
          case .second: configuration.trigger()
          }
        }
      )
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(.isButton)
      .accessibilityAction { configuration.trigger() }
      .accessibilityAction(named: Text("Actions")) { openActions() }
  }
}

@MainActor
struct FileActionsSheet<Actions: View>: View {
  let itemName: String
  let cancel: () -> Void
  let presentation: FileActionsPresentationStyle
  @ViewBuilder let actions: () -> Actions
  @Environment(\.raiunTheme) private var theme
  @AppStorage(RaiunChromeSurface.menu.storageKey)
  private var menuAppearance = RaiunSurfaceFinish.opaque.rawValue

  init(
    itemName: String, cancel: @escaping () -> Void,
    presentation: FileActionsPresentationStyle = .sheet,
    @ViewBuilder actions: @escaping () -> Actions
  ) {
    self.itemName = itemName
    self.cancel = cancel
    self.presentation = presentation
    self.actions = actions
  }

  var body: some View {
    switch presentation {
    case .sheet: sheetContent
    case .compactPanel: compactPanelContent
    }
  }

  private var options: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 4) {
        Text(verbatim: itemName)
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        actions()
          .buttonStyle(.borderless)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding()
    }
    .accessibilityIdentifier("files.actions.options")
  }

  private var sheetContent: some View {
    NavigationStack {
      options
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

  private var compactPanelContent: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Text("Actions")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
          .accessibilityIdentifier("files.actions.panel-title")
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Button(role: .cancel, action: cancel) {
          Text("Cancel")
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .keyboardShortcut(.cancelAction)
        .accessibilityIdentifier("files.actions.cancel")
      }
      .padding(.horizontal)
      .padding(.vertical, 4)

      Rectangle()
        .fill(theme.divider)
        .frame(height: 1)
        .accessibilityHidden(true)

      options
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background {
      let finish = RaiunSurfaceFinish(rawValue: menuAppearance) ?? .opaque
      if finish == .opaque {
        theme.surface
      } else {
        RaiunChromeBackground(finish: finish)
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .strokeBorder(theme.divider, lineWidth: 1)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
    .accessibilityAction(.escape) { cancel() }
  }
}

@MainActor
struct FavoritesFileActions: View {
  let item: CloudItem
  @ObservedObject var model: FavoritesModel
  var inline = false
  let dispatch: FileActionDispatch
  var isCurrent: @MainActor () -> Bool = { true }
  @EnvironmentObject private var store: AppStore

  var body: some View {
    if !item.isEncryptedBoundary,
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
      systemImage: desired ? "star" : "star.slash", inline: inline,
      dispatch: dispatch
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
