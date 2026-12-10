import SwiftUI

/// Keeps the local folder filter distinct from the explicitly opened account search.
struct BrowserTopSearchBar<AccountMenu: View>: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Binding var query: String
  let searchFocused: FocusState<Bool>.Binding
  let hasFolder: Bool
  let accountActionsEnabled: Bool
  let openMenu: (@MainActor () -> Void)?
  let openAccountSearch: @MainActor () -> Void
  let openNotifications: @MainActor () -> Void
  @ViewBuilder let accountMenu: () -> AccountMenu

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if dynamicTypeSize.isAccessibilitySize {
        HStack(spacing: 4) {
          navigationMenu
          Spacer(minLength: 0)
          accountActions
        }
        searchControl
      } else {
        if hasFolder { folderSearchLabel }
        HStack(spacing: 4) {
          navigationMenu
          searchControl
          accountActions
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("files.top-search-bar")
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

  @ViewBuilder private var searchControl: some View {
    if hasFolder {
      VStack(alignment: .leading, spacing: 4) {
        if dynamicTypeSize.isAccessibilitySize { folderSearchLabel }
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
    } else {
      Button("Search account", systemImage: "magnifyingglass", action: openAccountSearch)
        .font(.body)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(.horizontal, 12)
        .background(theme.surface, in: RoundedRectangle(cornerRadius: 24))
        .disabled(!accountActionsEnabled)
        .accessibilityIdentifier("files.search-account")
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
