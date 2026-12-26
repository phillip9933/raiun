import SwiftUI
import UIKit

/// Keeps the local folder filter distinct from the explicitly opened account search.
struct BrowserTopSearchBar<AccountMenu: View, DestinationAction: View>: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunCompactDrawerIsOpen) private var drawerOpen
  @ScaledMetric(relativeTo: .title2) private var wordmarkSize = 22.0
  @State private var requestsSearchFocus = false
  @Binding var searchExpanded: Bool
  @Binding var query: String
  let searchFocused: FocusState<Bool>.Binding
  let hasFolder: Bool
  let accountActionsEnabled: Bool
  let notificationsOpen: Bool
  let inlineAccountSearchOpen: Bool
  let destinationTitle: LocalizedStringKey?
  let openMenu: (@MainActor () -> Void)?
  let openAccountSearch: @MainActor () -> Void
  let openNotifications: @MainActor () -> Void
  @ViewBuilder let accountMenu: () -> AccountMenu
  @ViewBuilder let destinationAction: () -> DestinationAction

  private var searchVisible: Bool {
    hasFolder && !inlineAccountSearchOpen && (searchExpanded || !query.isEmpty)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 4) {
        navigationMenu
        if let destinationTitle {
          Text(destinationTitle)
            .font(.title3.weight(.semibold))
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("files.locations.title")
          destinationAction()
        } else {
          wordmark
          searchAction
        }
        accountActions
      }
      if destinationTitle == nil && searchVisible { folderSearch }
    }
    .padding(.horizontal, 12)
    .padding(.top, 8)
    .padding(.bottom, openMenu != nil && !searchVisible ? 0 : 8)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("files.top-search-bar")
  }

  private var wordmark: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 10) {
        crest
        wordmarkText
      }
      .fixedSize(horizontal: true, vertical: false)
      crest
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .allowsHitTesting(false)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text(verbatim: "Raiun"))
    .accessibilityAddTraits(.isHeader)
  }

  private var crest: some View {
    Image("RaiunCrest").resizable().scaledToFit().frame(width: 32, height: 32)
      .accessibilityHidden(true)
  }

  private var wordmarkText: some View {
    let font = UIFont.systemFont(ofSize: wordmarkSize, weight: .semibold)
    let size = ("Raiun" as NSString).size(withAttributes: [.font: font])
    return Canvas { context, viewport in
      context.draw(
        Text(verbatim: "Raiun").font(.system(size: wordmarkSize, weight: .semibold)),
        at: CGPoint(x: viewport.width / 2, y: viewport.height / 2))
    }
    .frame(width: ceil(size.width), height: ceil(size.height))
    .accessibilityHidden(true)
  }

  @ViewBuilder private var searchAction: some View {
    if inlineAccountSearchOpen || !hasFolder {
      Button(action: openAccountSearch) {
        Image(systemName: inlineAccountSearchOpen ? "xmark" : "magnifyingglass")
          .frame(width: 44, height: 44)
          .contentShape(Rectangle())
      }
      .disabled(!inlineAccountSearchOpen && !accountActionsEnabled)
      .accessibilityLabel(inlineAccountSearchOpen ? "Close search" : "Search account")
      .accessibilityIdentifier(
        inlineAccountSearchOpen ? "search.account.close" : "files.search-account"
      )
      .font(.system(size: 20))
    } else {
      if searchVisible {
        Button {
          requestsSearchFocus = false
          searchFocused.wrappedValue = false
          searchExpanded = false
          query = ""
        } label: {
          Image(systemName: "xmark")
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Close search")
        .accessibilityIdentifier("files.search.close")
        .font(.system(size: 20))
      } else {
        Button {
          requestsSearchFocus = true
          searchExpanded = true
        } label: {
          Image(systemName: "magnifyingglass")
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Search this folder")
        .accessibilityIdentifier("files.search.toggle")
        .font(.system(size: 20))
      }
    }
  }

  @ViewBuilder private var navigationMenu: some View {
    if let openMenu {
      BrowserNavigationMenuButton(tint: theme.accent, openMenu: openMenu)
        .frame(width: 44, height: 44)
    }
  }

  private var folderSearch: some View {
    VStack(alignment: .leading, spacing: 4) {
      BrowserSearchScope(account: false, change: openAccountSearch)
        .disabled(!accountActionsEnabled)
      HStack(spacing: 4) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: 18))
          .foregroundStyle(theme.mutedText).accessibilityHidden(true)
        TextField(
          "Search this folder", text: $query,
          prompt: Text("Name").foregroundStyle(theme.mutedText)
        )
        .font(.body)
        .focused(searchFocused)
        .submitLabel(.search)
        .onSubmit { searchFocused.wrappedValue = false }
        .accessibilityIdentifier("files.search")
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        if !query.isEmpty {
          Button {
            query = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 18))
              .frame(width: 44, height: 44)
              .contentShape(Rectangle())
          }
          .accessibilityLabel("Clear search")
          .accessibilityIdentifier("files.search.clear")
          .buttonStyle(.borderless)
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 4)
      .frame(minHeight: 44)
      .background(theme.surface, in: RoundedRectangle(cornerRadius: 24))
      .overlay {
        RoundedRectangle(cornerRadius: 24)
          .stroke(searchFocused.wrappedValue ? theme.accent : theme.divider, lineWidth: 1)
      }
    }
    .frame(maxWidth: .infinity)
    .task {
      guard requestsSearchFocus else { return }
      requestsSearchFocus = false
      guard searchExpanded, scenePhase == .active, !drawerOpen, !Task.isCancelled else { return }
      searchFocused.wrappedValue = true
    }
  }

  private var accountActions: some View {
    HStack(spacing: 4) {
      BrowserNotificationButton(
        enabled: accountActionsEnabled, inboxOpen: notificationsOpen, openInbox: openNotifications)
      accountMenu()
        .frame(width: 44, height: 44)
    }
    .font(.system(size: 20))
  }
}

/// Keeps the compact menu's touch and accessibility target on the native button.
private struct BrowserNavigationMenuButton: UIViewRepresentable {
  let tint: Color
  let openMenu: @MainActor () -> Void

  func makeCoordinator() -> Coordinator { Coordinator(openMenu: openMenu) }

  func makeUIView(context: Context) -> UIButton {
    let button = UIButton(type: .system)
    let symbol = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
    button.setImage(
      UIImage(systemName: "line.3.horizontal", withConfiguration: symbol), for: .normal)
    button.accessibilityLabel = String(localized: "Menu")
    button.accessibilityIdentifier = "navigation.menu"
    button.addTarget(
      context.coordinator, action: #selector(Coordinator.activate), for: .touchUpInside)
    return button
  }

  func updateUIView(_ button: UIButton, context: Context) {
    context.coordinator.openMenu = openMenu
    button.tintColor = UIColor(tint)
  }

  @MainActor final class Coordinator: NSObject {
    var openMenu: @MainActor () -> Void

    init(openMenu: @escaping @MainActor () -> Void) { self.openMenu = openMenu }

    @objc func activate() { openMenu() }
  }
}

/// Choosing account scope is the only way a local folder query crosses into server search.
struct BrowserSearchScope: View {
  let account: Bool
  let change: @MainActor () -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 8) { choices }.fixedSize(horizontal: true, vertical: false)
      VStack(alignment: .leading, spacing: 0) { choices }
    }
    .buttonStyle(.borderless)
    .font(.subheadline)
  }

  @ViewBuilder private var choices: some View {
    choice("This folder", selected: !account, identifier: "search.folder.scope")
    choice("Account", selected: account, identifier: "files.search-account")
  }

  private func choice(_ title: LocalizedStringKey, selected: Bool, identifier: String) -> some View
  {
    Button {
      if !selected { change() }
    } label: {
      HStack(spacing: 4) {
        if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
        Text(title).fixedSize(horizontal: false, vertical: true)
      }
      .padding(.horizontal, 8)
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier(identifier)
  }
}
