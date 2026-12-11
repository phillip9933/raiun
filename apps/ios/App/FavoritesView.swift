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
  let context: AccountSearchContext
  @ObservedObject var model: FavoritesModel
  let showsClose: Bool
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @State private var query = ""
  @State private var searchPresented = false
  @State private var visibleCount = 200
  // Favorites are unresolved locators, so retain server order until name order is chosen.
  @State private var nameSortAscending: Bool?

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
            HStack(alignment: .firstTextBaseline) {
              Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
              Text(failure).font(.body).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("favorites.error")
            }
            Button {
              refresh()
            } label: {
              Text("Refresh Favorites").font(.body)
                .fixedSize(horizontal: false, vertical: true)
            }.disabled(model.busy)
          }
        }
        if let listing = model.listing {
          let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
          let matchingRows = listing.rows.filter {
            name.isEmpty || $0.title.localizedCaseInsensitiveContains(name)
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
            ForEach(displayedRows.prefix(visibleCount)) { row in
              let remove: @MainActor () -> Void = {
                Task { await store.removeFavorite(row.locator, context: context) }
              }
              HStack(spacing: 4) {
                Button {
                  Task {
                    if await store.showFavorite(row.locator, context: context) {
                      onLocated()
                      if showsClose { dismiss() }
                    }
                  }
                } label: {
                  HStack {
                    Image(systemName: "star").accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                      Text(row.title).font(.body).foregroundStyle(.primary)
                      Text(row.locator.space.name).font(.caption).foregroundStyle(
                        theme.mutedText)
                      Text("Show in folder").font(.caption).foregroundStyle(theme.mutedText)
                    }.fixedSize(horizontal: false, vertical: true)
                  }
                  .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.busy)
                .contextMenu {
                  Button("Remove from Favorites", systemImage: "star.slash", action: remove)
                    .disabled(model.busy || store.isUITest)
                }
                Menu {
                  Button("Remove from Favorites", systemImage: "star.slash", action: remove)
                    .disabled(model.busy || store.isUITest)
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
