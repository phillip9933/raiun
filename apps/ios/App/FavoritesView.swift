import RaiunCore
import SwiftUI

struct FavoritesView: View {
  let context: AccountSearchContext
  let showsClose: Bool
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore

  init(
    context: AccountSearchContext, showsClose: Bool = true, onLocated: @escaping () -> Void
  ) {
    self.context = context
    self.showsClose = showsClose
    self.onLocated = onLocated
  }

  var body: some View {
    FavoritesContent(
      context: context, model: store.favorites, showsClose: showsClose, onLocated: onLocated)
  }
}

private struct FavoritesContent: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dynamicTypeSize) private var textSize
  let context: AccountSearchContext
  @ObservedObject var model: FavoritesModel
  let showsClose: Bool
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  private var fileDisplayPreferences = BrowserFileDisplayPreferences()
  @State private var query = ""
  @State private var searchPresented = false
  @State private var visibleCount = 200
  // Favorites are unresolved locators, so retain server order until name order is chosen.
  @State private var nameSortAscending: Bool?

  init(
    context: AccountSearchContext, model: FavoritesModel, showsClose: Bool,
    onLocated: @escaping () -> Void
  ) {
    self.context = context
    self.model = model
    self.showsClose = showsClose
    self.onLocated = onLocated
  }

  private var available: Bool { store.searchContextIsCurrent(context) }

  @ViewBuilder var body: some View {
    if showsClose {
      NavigationStack { content }
    } else {
      content
    }
  }

  private var content: some View {
    List {
      Section {
        Text(context.account.displayName).font(.headline)
        Text(context.account.server.host ?? "").font(.caption)
          .fixedSize(horizontal: false, vertical: true)
          .foregroundStyle(theme.mutedText)
          .accessibilityLabel("Server: \(context.account.server.host ?? "")")
        status
      }
      if !available {
        Text(AccountFavoritesError.unavailable.localizedDescription)
      } else {
        if model.busy {
          Section {
            ProgressView(progressTitle)
            Button("Cancel") { model.cancel() }
              .accessibilityIdentifier("favorites.cancel")
          }
        }
        if let failure = model.failure {
          Section {
            HStack(alignment: .top) {
              Image(systemName: "exclamationmark.triangle")
                .padding(.top, 2)
                .accessibilityHidden(true)
              Text(failure).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("favorites.error")
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
              refresh()
            } label: {
              Text("Refresh Favorites")
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(model.busy)
          }
        }
        if let listing = model.listing {
          let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
          let matchingRows = listing.rows.filter {
            fileDisplayPreferences.options.includes(name: $0.title, matching: name)
          }
          let displayedRows =
            nameSortAscending.map { ascending in
              FavoriteNameSort.ordered(matchingRows, ascending: ascending) {
                FavoriteNameSortKey(
                  name: $0.title, spaceID: $0.id.spaceID, resourceID: $0.id.resourceID)
              }
            } ?? matchingRows
          Section {
            if listing.rows.isEmpty {
              Text(
                model.provenance == .checked
                  ? "No Favorites when last checked." : "The saved list has no Favorites."
              )
              .accessibilityIdentifier("favorites.empty")
            }
            if !listing.rows.isEmpty && matchingRows.isEmpty {
              Text("No matching files")
                .accessibilityIdentifier("favorites.no-matches")
            }
            if fileDisplayPreferences.layout == .tiles, !displayedRows.isEmpty {
              LazyVGrid(
                columns: textSize.isAccessibilitySize
                  ? [GridItem(.flexible())]
                  : [GridItem(.adaptive(minimum: 150), spacing: 12)],
                alignment: .leading, spacing: 12
              ) {
                ForEach(displayedRows.prefix(visibleCount)) { row in
                  favoriteRow(row, layout: .tiles)
                }
              }
              .padding(.vertical, 8)
              .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
              .listRowBackground(theme.canvas)
              .listRowSeparator(.hidden)
            } else {
              ForEach(displayedRows.prefix(visibleCount)) { row in
                favoriteRow(row, layout: fileDisplayPreferences.layout)
                  .listRowBackground(theme.surface)
              }
            }
            if displayedRows.count > visibleCount {
              Button("Show more (\(visibleCount) of \(displayedRows.count) shown)") {
                visibleCount += 200
              }
            }
          }
        }
      }
    }
    .navigationTitle("Favorites")
    .searchable(
      text: $query, isPresented: $searchPresented,
      placement: .navigationBarDrawer(displayMode: .always), prompt: "Name"
    )
    .onChange(of: context.id) { _, _ in
      clearSearch()
      nameSortAscending = nil
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { clearSearch() }
    }
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Menu {
          Section("Name") {
            Button {
              nameSortAscending = true
            } label: {
              if nameSortAscending == true {
                Label("Ascending", systemImage: "checkmark")
              } else {
                Text("Ascending")
              }
            }
            Button {
              nameSortAscending = false
            } label: {
              if nameSortAscending == false {
                Label("Descending", systemImage: "checkmark")
              } else {
                Text("Descending")
              }
            }
          }
        } label: {
          Label("Sort", systemImage: "arrow.up.arrow.down")
        }
        .accessibilityIdentifier("favorites.sort")
      }
      ToolbarItem(placement: .primaryAction) {
        Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
          .disabled(!available || model.busy)
          .accessibilityIdentifier("favorites.refresh")
      }
      if available && model.listing?.rows.isEmpty == false {
        ToolbarItem(placement: .primaryAction) {
          let next = fileDisplayPreferences.layout.next
          Button(next.title, systemImage: next.image) { fileDisplayPreferences.layout = next }
            .accessibilityValue(Text(fileDisplayPreferences.layout.title))
            .accessibilityIdentifier("favorites.view-toggle")
            .disabled(model.busy)
        }
      }
    }
    .safeAreaInset(edge: .bottom) {
      if showsClose {
        Button {
          model.cancel()
          dismiss()
        } label: {
          Text("Close").font(.body).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(uiColor: .label))
        .accessibilityIdentifier("favorites.close")
        .padding()
        .background(.bar)
      }
    }
    .refreshable {
      if available && !model.busy {
        await store.loadFavorites(context: context, savedFirst: false)
      }
    }
    .task(id: context.id) { await store.loadFavorites(context: context) }
    .onChange(of: query) { _, _ in visibleCount = 200 }
    .onChange(of: available) { _, current in
      if !current {
        clearSearch()
        model.cancel()
      }
    }
    .onDisappear {
      clearSearch()
      model.cancel()
    }
  }

  private func favoriteRow(_ row: FavoriteRow, layout: BrowserFileLayout) -> some View {
    let remove: @MainActor () -> Void = {
      Task { await store.removeFavorite(row.locator, context: context) }
    }
    return HStack(spacing: 4) {
      Button {
        Task {
          if await store.showFavorite(row.locator, context: context) {
            onLocated()
            if showsClose { dismiss() }
          }
        }
      } label: {
        favoriteLabel(row, layout: layout)
          .frame(
            maxWidth: .infinity, minHeight: layout == .condensed ? 44 : 48,
            alignment: .leading
          )
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(model.busy)

      Menu {
        removeAction(remove)
      } label: {
        Image(systemName: "ellipsis")
          .font(.body.weight(.semibold))
          .frame(width: 44, height: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .accessibilityLabel("Actions")
      .accessibilityIdentifier("favorites.row.actions")
      .disabled(model.busy || store.isUITest)
    }
    .padding(layout == .tiles ? 12 : 0)
    .frame(maxWidth: .infinity, minHeight: layout == .tiles ? 164 : nil, alignment: .topLeading)
    .background {
      if layout == .tiles {
        theme.surface.clipShape(.rect(cornerRadius: 14))
      }
    }
    .contextMenu {
      removeAction(remove)
    }
  }

  @ViewBuilder private func favoriteLabel(_ row: FavoriteRow, layout: BrowserFileLayout)
    -> some View
  {
    if layout == .tiles {
      VStack(alignment: .leading, spacing: 8) {
        Image(systemName: "star")
          .font(.title2)
          .foregroundStyle(theme.accent)
          .frame(maxWidth: .infinity, minHeight: 40, alignment: .center)
          .accessibilityHidden(true)
        Text(verbatim: row.title)
          .font(.body)
          .foregroundStyle(.primary)
          .lineLimit(textSize.isAccessibilitySize ? nil : 3)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityLabel(Text(verbatim: row.title))
        Text(row.locator.space.name)
          .font(.caption)
          .foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
        Text("Show in folder")
          .font(.caption)
          .foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    } else {
      HStack(spacing: 8) {
        Image(systemName: "star")
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: layout == .condensed ? 1 : 4) {
          Text(verbatim: row.title)
            .font(.body)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(Text(verbatim: row.title))
          Text(row.locator.space.name)
            .font(.caption)
            .foregroundStyle(theme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
          Text("Show in folder")
            .font(.caption)
            .foregroundStyle(theme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  @ViewBuilder private func removeAction(_ remove: @escaping @MainActor () -> Void) -> some View {
    Button("Remove from Favorites", systemImage: "star.slash", action: remove)
      .disabled(model.busy || store.isUITest)
  }

  @ViewBuilder private var status: some View {
    switch model.provenance {
    case .unknown: Text("Favorites has not been checked yet.")
    case .saved:
      if let listing = model.listing {
        Text(
          "Saved \(listing.fetchedAt.formatted(date: .abbreviated, time: .shortened)). May be out of date."
        )
      }
    case .checked:
      if let listing = model.listing {
        Text("Checked \(listing.fetchedAt.formatted(date: .abbreviated, time: .shortened)).")
      }
    }
  }

  private var progressTitle: String {
    switch model.phase {
    case .loading: "Opening Favorites…"
    case .refreshing: "Refreshing Favorites…"
    case .changing: "Changing Favorites…"
    case .locating: "Checking the location…"
    case .idle: "Favorites"
    }
  }

  private func clearSearch() {
    query = ""
    searchPresented = false
    visibleCount = 200
  }

  private func refresh() {
    Task { await store.loadFavorites(context: context, savedFirst: false) }
  }
}
