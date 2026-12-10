import SwiftUI

/// Keeps the local folder filter distinct from the explicitly opened account search.
struct BrowserTopSearchBar<AccountMenu: View>: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunCompactDrawerIsOpen) private var drawerOpen
  @State private var requestsSearchFocus = false
  @Binding var searchExpanded: Bool
  @Binding var query: String
  let searchFocused: FocusState<Bool>.Binding
  let hasFolder: Bool
  let accountActionsEnabled: Bool
  let openMenu: (@MainActor () -> Void)?
  let openAccountSearch: @MainActor () -> Void
  let openNotifications: @MainActor () -> Void
  @ViewBuilder let accountMenu: () -> AccountMenu

  private var searchVisible: Bool { hasFolder && (searchExpanded || !query.isEmpty) }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 4) {
        navigationMenu
        wordmark
        searchAction
        accountActions
      }
      if searchVisible { folderSearch }
    }
    .padding(.horizontal, 12)
    .padding(.top, 8)
    .padding(.bottom, openMenu != nil && !searchVisible ? 4 : 8)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("files.top-search-bar")
  }

  private var wordmark: some View {
    ViewThatFits(in: .horizontal) {
      RaiunBrand().fixedSize(horizontal: true, vertical: false)
      Image("RaiunCrest").resizable().scaledToFit().frame(width: 32, height: 32)
        .accessibilityLabel("Raiun")
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityAddTraits(.isHeader)
  }

  @ViewBuilder private var searchAction: some View {
    if hasFolder {
      if searchVisible {
        Button("Close search", systemImage: "xmark") {
          requestsSearchFocus = false
          searchFocused.wrappedValue = false
          searchExpanded = false
          query = ""
        }
        .accessibilityIdentifier("files.search.close")
        .labelStyle(.iconOnly)
        .font(.system(size: 20))
        .frame(width: 44, height: 44)
      } else {
        Button("Search this folder", systemImage: "magnifyingglass") {
          requestsSearchFocus = true
          searchExpanded = true
        }
        .accessibilityIdentifier("files.search.toggle")
        .labelStyle(.iconOnly)
        .font(.system(size: 20))
        .frame(width: 44, height: 44)
      }
    } else {
      Button("Search account", systemImage: "magnifyingglass", action: openAccountSearch)
        .disabled(!accountActionsEnabled)
        .accessibilityIdentifier("files.search-account")
        .labelStyle(.iconOnly)
        .font(.system(size: 20))
        .frame(width: 44, height: 44)
    }
  }

  private var folderSearchLabel: some View {
    Text("Search this folder")
      .font(.caption).foregroundStyle(theme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private var navigationMenu: some View {
    if let openMenu {
      Button("Menu", systemImage: "line.3.horizontal", action: openMenu)
        .labelStyle(.iconOnly)
        .font(.system(size: 20))
        .frame(width: 44, height: 44)
        .accessibilityIdentifier("navigation.menu")
    }
  }

  private var folderSearch: some View {
    VStack(alignment: .leading, spacing: 4) {
      folderSearchLabel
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
            Image(systemName: "xmark.circle.fill").font(.system(size: 18))
          }
          .frame(width: 44, height: 44)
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
      Button("Notifications", systemImage: "bell", action: openNotifications)
        .labelStyle(.iconOnly)
        .accessibilityIdentifier("files.notifications")
        .frame(width: 44, height: 44)
        .disabled(!accountActionsEnabled)
      accountMenu()
        .frame(width: 44, height: 44)
    }
    .font(.system(size: 20))
  }
}
