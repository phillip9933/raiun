import RaiunCore
import SwiftUI
import UIKit

/// UIKit exposes its preferred-content-size font behavior directly to the native
/// accessibility audit, while retaining the flexible multiline layout of SwiftUI.
struct PreferredSizeNotice: UIViewRepresentable {
  let text: String
  let identifier: String
  var textStyle: UIFont.TextStyle = .body
  var color: UIColor = .label

  func makeUIView(context: Context) -> UILabel {
    let label = UILabel()
    label.adjustsFontForContentSizeCategory = true
    label.numberOfLines = 0
    label.lineBreakMode = .byWordWrapping
    label.accessibilityIdentifier = identifier
    return label
  }

  func updateUIView(_ label: UILabel, context: Context) {
    label.text = text
    label.textColor = color
    label.font = .preferredFont(forTextStyle: textStyle, compatibleWith: label.traitCollection)
    label.invalidateIntrinsicContentSize()
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
    guard let width = proposal.width, width.isFinite else { return nil }
    let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
    return CGSize(width: width, height: ceil(height))
  }
}

struct PreferredSizeActionButton: UIViewRepresentable {
  @Environment(\.raiunTheme) private var theme
  let title: String
  let identifier: String
  let isEnabled: Bool
  let action: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator(action: action) }

  func makeUIView(context: Context) -> UIButton {
    let button = UIButton(type: .system)
    button.titleLabel?.font = .preferredFont(forTextStyle: .body)
    button.titleLabel?.adjustsFontForContentSizeCategory = true
    button.titleLabel?.numberOfLines = 0
    button.titleLabel?.lineBreakMode = .byWordWrapping
    button.contentHorizontalAlignment = .leading
    button.contentVerticalAlignment = .center
    button.accessibilityIdentifier = identifier
    button.addTarget(
      context.coordinator, action: #selector(Coordinator.activate), for: .touchUpInside)
    return button
  }

  func updateUIView(_ button: UIButton, context: Context) {
    context.coordinator.action = action
    button.setTitle(title, for: .normal)
    button.titleLabel?.font = .preferredFont(
      forTextStyle: .body, compatibleWith: button.traitCollection)
    button.tintColor = UIColor(theme.accent)
    button.isEnabled = isEnabled
    button.invalidateIntrinsicContentSize()
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
    guard let width = proposal.width, width.isFinite else { return nil }
    let titleSize =
      uiView.titleLabel?.sizeThatFits(
        CGSize(width: width, height: .greatestFiniteMagnitude)) ?? .zero
    return CGSize(width: width, height: max(44, titleSize.height + 20))
  }

  final class Coordinator: NSObject {
    var action: () -> Void
    init(action: @escaping () -> Void) { self.action = action }
    @objc func activate() { action() }
  }
}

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
  @AppStorage(FileListAppearance.dividersKey)
  private var showFileRowDividers = FileListAppearance.dividersDefault
  @State private var query = ""
  @State private var searchPresented = false
  @State private var visibleCount = 200
  @State private var sort = BrowserFolderSort()
  @State private var orderedFavorites: (request: FavoritesDisplayRequest, rows: [FavoriteRow])?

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

  private var allowsSampleRowMenu: Bool {
    #if DEBUG
      FavoritesLayoutUITestFixture.enabled(in: store, context: context)
    #else
      false
    #endif
  }

  private var availableSorts: [BrowserFolderSort.Criterion] {
    guard let listing = model.listing else { return [.name] }
    return BrowserFolderSort.Criterion.allCases.filter(listing.availableSorts.contains)
  }

  private var currentSort: BrowserFolderSort {
    availableSorts.contains(sort.criterion) ? sort : BrowserFolderSort()
  }

  private var displayRequest: FavoritesDisplayRequest? {
    guard available, scenePhase == .active, let listing = model.listing else { return nil }
    return FavoritesDisplayRequest(
      listingID: listing.id, query: query.trimmingCharacters(in: .whitespacesAndNewlines),
      showHidden: fileDisplayPreferences.showHidden, sort: currentSort)
  }

  var body: some View {
    let request = displayRequest
    List {
      Section {
        if showsClose || UIDevice.current.userInterfaceIdiom != .phone {
          Text(context.account.displayName).font(.headline)
          Text(context.account.server.host ?? "").font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(theme.mutedText)
            .accessibilityLabel("Server: \(context.account.server.host ?? "")")
        }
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
              if !textSize.isAccessibilitySize {
                Image(systemName: "exclamationmark.triangle")
                  .padding(.top, 2)
                  .accessibilityHidden(true)
              }
              PreferredSizeNotice(text: failure, identifier: "favorites.error")
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            PreferredSizeActionButton(
              title: String(localized: "Refresh Favorites"), identifier: "favorites.refresh",
              isEnabled: !model.busy, action: refresh
            )
            .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        if let listing = model.listing {
          let displayedRows = request == orderedFavorites?.request ? orderedFavorites?.rows : nil
          Section {
            if listing.rows.isEmpty {
              Text(
                model.provenance == .checked
                  ? "No Favorites when last checked." : "The saved list has no Favorites."
              )
              .accessibilityIdentifier("favorites.empty")
            } else if let displayedRows, displayedRows.isEmpty {
              Text("No matching files")
                .accessibilityIdentifier("favorites.no-matches")
            } else if let displayedRows {
              favoriteRows(displayedRows)
            } else if !model.busy, request != nil {
              ProgressView("Opening Favorites…")
            }
          }
        }
      }
    }
    .scrollContentBackground(.hidden)
    .background {
      if available && scenePhase == .active {
        RaiunWallpaperCanvas()
      } else {
        theme.canvas
      }
    }
    .navigationTitle("Favorites")
    .searchable(
      text: $query, isPresented: $searchPresented,
      placement: .navigationBarDrawer(displayMode: .always), prompt: "Name"
    )
    .onChange(of: context.id) { _, _ in
      clearSearch()
      sort = BrowserFolderSort()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active {
        clearSearch()
        orderedFavorites = nil
      }
    }
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Menu {
          Picker(
            "Sort",
            selection: Binding(
              get: { currentSort.criterion },
              set: { sort = BrowserFolderSort(criterion: $0, ascending: currentSort.ascending) })
          ) {
            ForEach(availableSorts, id: \.self) { criterion in
              Text(criterion.title).tag(criterion)
            }
          }
          Button(currentSort.ascending ? "Descending" : "Ascending") {
            sort = BrowserFolderSort(
              criterion: currentSort.criterion, ascending: !currentSort.ascending)
          }
        } label: {
          Label("Sort", systemImage: "arrow.up.arrow.down")
        }
        .accessibilityIdentifier("favorites.sort")
        .accessibilityValue(
          Text(currentSort.criterion.title) + Text(verbatim: ", ")
            + Text(currentSort.ascending ? "Ascending" : "Descending"))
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
    .task(id: request) {
      guard let request, let listing = model.listing, listing.id == request.listingID,
        orderedFavorites?.request != request
      else { return }
      guard let rows = try? await request.displayedRows(listing.rows), !Task.isCancelled,
        displayRequest == request
      else { return }
      visibleCount = 200
      orderedFavorites = (request, rows)
    }
    .onChange(of: query) { _, _ in visibleCount = 200 }
    .onChange(of: available) { _, current in
      if !current {
        clearSearch()
        orderedFavorites = nil
        model.cancel()
      }
    }
    .onDisappear {
      clearSearch()
      orderedFavorites = nil
      model.cancel()
    }
  }

  @ViewBuilder private func favoriteRows(_ rows: [FavoriteRow]) -> some View {
    if fileDisplayPreferences.layout == .tiles {
      LazyVGrid(
        columns: textSize.isAccessibilitySize
          ? [GridItem(.flexible())]
          : [GridItem(.adaptive(minimum: 150), spacing: 12)],
        alignment: .leading, spacing: 12
      ) {
        ForEach(rows.prefix(visibleCount)) { row in
          favoriteRow(row, layout: .tiles)
        }
      }
      .padding(.vertical, 8)
      .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
      .listRowBackground(Color.clear)
      .listRowSeparator(.hidden)
    } else {
      ForEach(rows.prefix(visibleCount)) { row in
        favoriteRow(row, layout: fileDisplayPreferences.layout)
          .listRowBackground(theme.surface)
          .listRowSeparator(showFileRowDividers ? .visible : .hidden)
          .listRowSeparatorTint(theme.divider)
      }
    }
    if rows.count > visibleCount {
      Button("Show more (\(visibleCount) of \(rows.count) shown)") { visibleCount += 200 }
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
      .disabled(model.busy || store.isUITest)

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
      .disabled(model.busy || (store.isUITest && !allowsSampleRowMenu))
    }
    .padding(layout == .tiles ? 12 : 0)
    .frame(maxWidth: .infinity, minHeight: layout == .tiles ? 164 : nil, alignment: .topLeading)
    .background {
      if layout == .tiles {
        RaiunFileTileSurface().clipShape(.rect(cornerRadius: 14))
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
    case .unknown where model.failure == nil && !model.busy:
      Text("Favorites has not been checked yet.")
    case .unknown:
      EmptyView()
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
