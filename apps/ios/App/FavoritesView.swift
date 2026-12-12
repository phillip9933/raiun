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
  var alignment: NSTextAlignment = .natural
  var reservesTitleWrap = false

  func makeUIView(context: Context) -> UILabel {
    let label = UILabel()
    label.adjustsFontForContentSizeCategory = true
    label.numberOfLines = 0
    label.lineBreakMode = .byWordWrapping
    if reservesTitleWrap {
      label.setContentCompressionResistancePriority(.required, for: .vertical)
    }
    label.accessibilityIdentifier = identifier
    return label
  }

  func updateUIView(_ label: UILabel, context: Context) {
    // UILabel invalidates its own size on text and font changes. Invalidating it
    // on every pass can keep a self-sizing list in a layout cycle.
    if !(label.text ?? "").utf8.elementsEqual(text.utf8) { label.text = text }
    if label.textColor != color { label.textColor = color }
    if label.textAlignment != alignment { label.textAlignment = alignment }
    let font = UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: label.traitCollection)
    if label.font != font { label.font = font }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
    guard let width = proposal.width, width.isFinite else { return nil }
    let measured = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    var height = ceil(measured.height)
    if reservesTitleWrap, width > 0, let font = uiView.font {
      // A List can reuse the old cell height while Dynamic Type reflows the
      // filename. Reserve a second line if larger standard text needs one.
      let next = UIFont.preferredFont(
        forTextStyle: textStyle,
        compatibleWith: UITraitCollection(preferredContentSizeCategory: .extraExtraExtraLarge))
      if font.pointSize < next.pointSize,
        (text as NSString).size(withAttributes: [.font: next]).width > width
      {
        height = max(height, ceil(2 * font.lineHeight))
      }
    }
    return CGSize(width: width, height: height)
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

private struct FavoriteActionsTarget: Equatable {
  let contextID: UUID
  let sceneID: AppLockSceneState.ID?
  let request: FavoritesDisplayRequest
  let layout: BrowserFileLayout
  let locator: FavoriteLocator
}

private struct FavoritesContent: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dynamicTypeSize) private var textSize
  let context: AccountSearchContext
  @ObservedObject var model: FavoritesModel
  let showsClose: Bool
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @StateObject private var thumbnails = BrowserThumbnails()
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  private var fileDisplayPreferences = BrowserFileDisplayPreferences()
  @AppStorage(FileListAppearance.dividersKey)
  private var showFileRowDividers = FileListAppearance.dividersDefault
  @State private var query = ""
  @State private var searchPresented = false
  @State private var visibleCount = 200
  @State private var sort = BrowserFolderSort()
  @State private var shownActions: FavoriteActionsTarget?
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

  private var allowsSampleRowActions: Bool {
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
    return
      scopedContent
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
      .onChange(of: query) { _, _ in
        shownActions = nil
        visibleCount = 200
      }
      .onChange(of: available) { _, current in
        if !current {
          thumbnails.invalidate()
          clearSearch()
          orderedFavorites = nil
          model.cancel()
        }
      }
      .onDisappear {
        thumbnails.invalidate()
        clearSearch()
        orderedFavorites = nil
        model.cancel()
      }
  }

  private var scopedContent: some View {
    selectionContent
      .toolbar { favoritesToolbar }
      .safeAreaInset(edge: .bottom) { closeControl }
  }

  private var thumbnailContent: some View {
    navigationContent
      .onChange(of: library.offline) { _, _ in thumbnails.invalidate() }
      .onChange(of: model.listing?.id) { _, _ in thumbnails.invalidate() }
  }

  private var selectionContent: some View {
    thumbnailContent
      .onChange(of: context.id) { _, _ in
        thumbnails.invalidate()
        clearSearch()
        sort = BrowserFolderSort()
      }
      .onChange(of: scenePhase) { _, phase in
        if phase != .active {
          thumbnails.invalidate()
          clearSearch()
          orderedFavorites = nil
        }
      }
      .onChange(of: sceneID) { _, _ in
        thumbnails.invalidate()
        shownActions = nil
      }
      .onReceive(store.appLock.objectWillChange) { _ in
        thumbnails.invalidate()
        shownActions = nil
      }
      .onChange(of: displayRequest) { _, _ in shownActions = nil }
      .onChange(of: fileDisplayPreferences.layout) { _, _ in shownActions = nil }
      .onChange(of: searchPresented) { _, _ in shownActions = nil }
      .onChange(of: model.busy) { _, busy in
        if busy { shownActions = nil }
      }
  }

  @ViewBuilder private var closeControl: some View {
    if showsClose {
      Button {
        shownActions = nil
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

  private var navigationContent: some View {
    collection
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
  }

  @ToolbarContentBuilder private var favoritesToolbar: some ToolbarContent {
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

  private var collection: some View {
    List {
      accountSummary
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
        if let failure = model.failure { failureSection(failure) }
        if let listing = model.listing { listingSection(listing, request: displayRequest) }
      }
    }
  }

  private var accountSummary: some View {
    Section {
      if UIDevice.current.userInterfaceIdiom != .phone {
        Text(context.account.displayName).font(.headline)
        Text(context.account.server.host ?? "").font(.caption)
          .fixedSize(horizontal: false, vertical: true)
          .foregroundStyle(theme.mutedText)
          .accessibilityLabel("Server: \(context.account.server.host ?? "")")
      }
      status
    }
  }

  private func failureSection(_ failure: String) -> some View {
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

  private func listingSection(_ listing: FavoritesListing, request: FavoritesDisplayRequest?)
    -> some View
  {
    let displayedRows = request == orderedFavorites?.request ? orderedFavorites?.rows : nil
    return Section {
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
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 4) {
        Button {
          shownActions = nil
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
        .contextMenu {
          removeAction { removeFavorite(row) }
        }

        rowActionsButton(row)
      }
      rowActionsPanel(row)
    }
    .padding(layout == .tiles ? 12 : 0)
    .frame(maxWidth: .infinity, minHeight: layout == .tiles ? 164 : nil, alignment: .topLeading)
    .background {
      if layout == .tiles {
        RaiunFileTileSurface().clipShape(.rect(cornerRadius: 14))
      }
    }
  }

  private func actionsTarget(for row: FavoriteRow) -> FavoriteActionsTarget? {
    guard !model.busy, !store.isUITest || allowsSampleRowActions,
      let request = displayRequest, request == orderedFavorites?.request,
      row.locator.accountID.utf8.elementsEqual(context.account.id.utf8)
    else { return nil }
    return FavoriteActionsTarget(
      contextID: context.id, sceneID: sceneID, request: request,
      layout: fileDisplayPreferences.layout, locator: row.locator)
  }

  private func rowActionsButton(_ row: FavoriteRow) -> some View {
    let target = actionsTarget(for: row)
    let expanded = target != nil && shownActions == target
    return Button {
      guard let target, actionsTarget(for: row) == target,
        visibleRowMatches(row)
      else { return }
      shownActions = shownActions == target ? nil : target
    } label: {
      Image(systemName: expanded ? "chevron.up" : "ellipsis")
        .font(.body.weight(.semibold))
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .accessibilityLabel("Actions for \(row.title)")
    .accessibilityAddTraits(expanded ? .isSelected : [])
    .accessibilityIdentifier("favorites.row.actions")
    .disabled(target == nil)
  }

  @ViewBuilder private func rowActionsPanel(_ row: FavoriteRow) -> some View {
    if let target = actionsTarget(for: row), shownActions == target {
      VStack(alignment: .leading, spacing: 4) {
        removeAction {
          guard shownActions == target, actionsTarget(for: row) == target,
            visibleRowMatches(row)
          else { return }
          removeFavorite(row)
        }
        Button("Close actions") { shownActions = nil }
      }
      .buttonStyle(BrowserToolbarButtonStyle())
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(8)
      .background(theme.surface, in: RoundedRectangle(cornerRadius: 12))
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("favorites.row.actions-panel")
    }
  }

  private func visibleRowMatches(_ row: FavoriteRow) -> Bool {
    orderedFavorites?.rows.prefix(visibleCount).contains { $0.locator == row.locator } == true
  }

  private func removeFavorite(_ row: FavoriteRow) {
    shownActions = nil
    guard !store.isUITest, !model.busy else { return }
    Task { await store.removeFavorite(row.locator, context: context) }
  }

  @ViewBuilder private func favoriteIcon(_ row: FavoriteRow, layout: BrowserFileLayout)
    -> some View
  {
    let fallback = Image(systemName: "star").accessibilityHidden(true)
    if !store.isUITest, available, scenePhase == .active,
      let request = displayRequest, request == orderedFavorites?.request,
      model.context?.generation == context.generation, model.context?.account == context.account,
      let record = row.savedThumbnail(account: context.account, records: library.offline)
    {
      let tile = layout == .tiles
      OfflineImageThumbnail(
        record: record, thumbnails: thumbnails,
        width: tile ? 80 : (layout == .condensed ? 24 : 34),
        height: tile ? 48 : (layout == .condensed ? 21 : 26)
      ) { fallback }
    } else {
      fallback
    }
  }

  @ViewBuilder private func favoriteLabel(_ row: FavoriteRow, layout: BrowserFileLayout)
    -> some View
  {
    if layout == .tiles {
      VStack(alignment: .leading, spacing: 8) {
        favoriteIcon(row, layout: layout)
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
        favoriteIcon(row, layout: layout)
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
    shownActions = nil
    query = ""
    searchPresented = false
    visibleCount = 200
  }

  private func refresh() {
    shownActions = nil
    Task { await store.loadFavorites(context: context, savedFirst: false) }
  }
}
