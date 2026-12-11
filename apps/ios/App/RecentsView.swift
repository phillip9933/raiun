import RaiunCore
import SwiftUI
import UIKit

/// The Recents store already supplies newest presentations first. Keep that
/// history order (including ties) until the user explicitly chooses another view.
enum RecentsCollectionSort {
  case name, dateOpened

  func ordered<Entry>(
    _ entries: [Entry], ascending: Bool, name: (Entry) -> String
  ) -> [Entry] {
    if self == .dateOpened { return ascending ? Array(entries.reversed()) : entries }
    return entries.enumerated().sorted { lhs, rhs in
      let order = name(lhs.element).localizedStandardCompare(name(rhs.element))
      if order == .orderedSame { return lhs.offset < rhs.offset }
      return order == (ascending ? .orderedAscending : .orderedDescending)
    }.map(\.element)
  }
}

private struct RecentSavedCopyScope {
  let id = UUID()
  let contextID: UUID
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let admission: AppLockController.Admission
  let locator: RecentFileLocator
  let record: OfflineRecord
}

private enum RecentSavedCopyFailure: Equatable {
  case unavailable
  case cannotOpen
}

struct RecentsView: View {
  let context: AccountSearchContext
  let showsClose: Bool
  let onOpen: (@MainActor (RecentFileOpenRequest) -> Void)?
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore

  init(
    context: AccountSearchContext, showsClose: Bool = true,
    onOpen: (@MainActor (RecentFileOpenRequest) -> Void)? = nil,
    onLocated: @escaping () -> Void
  ) {
    self.context = context
    self.showsClose = showsClose
    self.onOpen = onOpen
    self.onLocated = onLocated
  }

  var body: some View {
    RecentsContent(
      context: context, model: store.recents, showsClose: showsClose,
      onOpen: onOpen, onLocated: onLocated)
  }
}

private struct RecentsContent: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dynamicTypeSize) private var textSize
  let context: AccountSearchContext
  @ObservedObject var model: RecentsModel
  let showsClose: Bool
  let onOpen: (@MainActor (RecentFileOpenRequest) -> Void)?
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  private var fileDisplayPreferences = BrowserFileDisplayPreferences()
  @AppStorage(FileListAppearance.dividersKey)
  private var showFileRowDividers = FileListAppearance.dividersDefault
  @State private var query = ""
  @State private var searchPresented = false
  @State private var sort = RecentsCollectionSort.dateOpened
  @State private var sortAscending = false
  @State private var shownActions: RecentFileLocator?
  @State private var actionTask: Task<Void, Never>?
  @State private var actionID = UUID()
  @StateObject private var thumbnails = BrowserThumbnails()
  @State private var savedCopyHost = LocalPreviewPresentationHost()
  @State private var savedCopyScope: RecentSavedCopyScope?
  @State private var savedCopyPreview: LocalPreviewLifetime?
  @State private var savedCopyFailure: RecentSavedCopyFailure?

  init(
    context: AccountSearchContext, model: RecentsModel, showsClose: Bool,
    onOpen: (@MainActor (RecentFileOpenRequest) -> Void)?,
    onLocated: @escaping () -> Void
  ) {
    self.context = context
    self.model = model
    self.showsClose = showsClose
    self.onOpen = onOpen
    self.onLocated = onLocated
  }

  private var available: Bool { store.searchContextIsCurrent(context) }
  private var fileDisplay: BrowserFileDisplay { fileDisplayPreferences.options }
  private var canUseRowActions: Bool { available && scenePhase == .active && !model.busy }

  private var visibleEntries: [RecentFileLocator] {
    let nameQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return model.entries.filter { fileDisplay.includes(name: $0.name, matching: nameQuery) }
  }

  var body: some View {
    scopedContent
      .task(id: context.id) { await store.loadRecents(context: context) }
      .refreshable {
        if available && !model.busy { await store.loadRecents(context: context) }
      }
      .onChange(of: available) { _, current in
        if !current {
          thumbnails.invalidate()
          clearSearch()
          actionTask?.cancel()
          revokeSavedCopyScope()
        }
      }
      .onReceive(store.appLock.objectWillChange) { _ in
        thumbnails.invalidate()
        shownActions = nil
        revokeSavedCopyScope()
      }
      .alert(
        "Open saved copy",
        isPresented: Binding(
          get: { savedCopyFailure != nil },
          set: { if !$0 { savedCopyFailure = nil } })
      ) {
        Button("OK", role: .cancel) { savedCopyFailure = nil }
      } message: {
        if savedCopyFailure == .unavailable {
          Text("This saved copy is no longer available.")
        } else {
          Text("Couldn’t open the saved copy. Check it in Offline and try again.")
        }
      }
      .onDisappear {
        thumbnails.invalidate()
        clearSearch()
        actionTask?.cancel()
        revokeSavedCopyScope()
      }
  }

  private var scopedContent: some View {
    selectionContent
      .onChange(of: context.id) { _, _ in
        thumbnails.invalidate()
        clearSearch()
        sort = .dateOpened
        sortAscending = false
      }
      .onChange(of: scenePhase) { _, phase in
        if phase != .active {
          thumbnails.invalidate()
          clearSearch()
          revokeSavedCopyScope()
        }
      }
      .onChange(of: sceneID) { _, _ in
        thumbnails.invalidate()
        shownActions = nil
        revokeSavedCopyScope()
      }
      .onChange(of: savedCopyScope.map(savedCopyScopeIsCurrent) == true) { _, current in
        if !current { revokeSavedCopyScope() }
      }
      .safeAreaInset(edge: .bottom) {
        if showsClose {
          Button {
            shownActions = nil
            actionTask?.cancel()
            dismiss()
          } label: {
            Text("Close").font(.body).fixedSize(horizontal: false, vertical: true)
              .foregroundStyle(Color(uiColor: .systemBackground))
              .frame(maxWidth: .infinity, minHeight: 48)
          }
          .buttonStyle(.borderedProminent)
          .tint(Color(uiColor: .label))
          .accessibilityIdentifier("recents.close")
          .padding()
          .background(.bar)
        }
      }
  }

  private var selectionContent: some View {
    navigationContent
      .onChange(of: query) { _, _ in shownActions = nil }
      .onChange(of: searchPresented) { _, _ in shownActions = nil }
      .onChange(of: fileDisplayPreferences.showHidden) { _, _ in shownActions = nil }
      .onChange(of: fileDisplayPreferences.layout) { _, _ in shownActions = nil }
      .onChange(of: library.offline) { _, _ in thumbnails.invalidate() }
      .onChange(of: model.entries) { _, _ in
        thumbnails.invalidate()
        shownActions = nil
      }
      .onChange(of: canUseRowActions) { _, current in
        if !current { shownActions = nil }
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
      .background {
        if showsClose {
          LocalPreviewAnchor(host: savedCopyHost)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
      }
      .navigationTitle("Recents")
      .toolbar { recentsToolbar }
      .searchable(
        text: $query, isPresented: $searchPresented,
        placement: .navigationBarDrawer(displayMode: .always), prompt: "Name"
      )
  }

  @ToolbarContentBuilder private var recentsToolbar: some ToolbarContent {
    if available && model.loaded && !model.entries.isEmpty {
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          Section("Date opened") {
            sortOption(.dateOpened, ascending: false, label: "Newest first")
            sortOption(.dateOpened, ascending: true, label: "Oldest first")
          }
          Section("Name") {
            sortOption(.name, ascending: true, label: "Ascending")
            sortOption(.name, ascending: false, label: "Descending")
          }
        } label: {
          Label("Sort", systemImage: "arrow.up.arrow.down")
        }
        .accessibilityIdentifier("recents.sort")
        .disabled(model.busy || scenePhase != .active)
      }
      ToolbarItem(placement: .topBarTrailing) {
        let next = fileDisplayPreferences.layout.next
        Button(next.title, systemImage: next.image) { fileDisplayPreferences.layout = next }
          .accessibilityValue(Text(fileDisplayPreferences.layout.title))
          .accessibilityIdentifier("recents.view-toggle")
          .disabled(model.busy)
      }
    }
  }

  private var collection: some View {
    List {
      accountSummary
      if available {
        if model.busy { ProgressView("Opening Recents…") }
        if let failure = model.failure { failureSection(failure) }
        results
      } else {
        Text("This account or folder changed. Close Recents and open it again.")
      }
    }
  }

  private var accountSummary: some View {
    Section {
      if UIDevice.current.userInterfaceIdiom != .phone {
        Text(context.account.displayName).font(.headline)
          .fixedSize(horizontal: false, vertical: true)
        Text(context.account.server.host ?? "").font(.caption)
          .foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityLabel("Server: \(context.account.server.host ?? "")")
      }
    } footer: {
      if available && !model.entries.isEmpty {
        Text("Recently opened files on this device. Removing an entry leaves the file unchanged.")
          .font(.caption).foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("recents.removal-note")
      }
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
        PreferredSizeNotice(text: failure, identifier: "recents.error")
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      if model.canRetryFailure {
        PreferredSizeActionButton(
          title: String(localized: "Try again"), identifier: "recents.retry",
          isEnabled: !model.busy, action: reload
        )
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }

  @ViewBuilder private var results: some View {
    if model.loaded && model.entries.isEmpty {
      Section {
        Text("No recent files").accessibilityIdentifier("recents.empty")
        Text("Open a supported saved file to add it to Recents.")
          .foregroundStyle(theme.mutedText)
      }
    }
    let matchingEntries = sort.ordered(
      visibleEntries, ascending: sortAscending, name: { $0.name })
    if model.loaded && !model.entries.isEmpty && matchingEntries.isEmpty {
      Section {
        Text("No matching files")
          .accessibilityIdentifier("recents.no-matches")
      }
    }
    if fileDisplayPreferences.layout == .tiles && !matchingEntries.isEmpty {
      Section {
        LazyVGrid(
          columns: textSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.adaptive(minimum: 150), spacing: 12)],
          spacing: 12
        ) {
          ForEach(matchingEntries, id: \.self) { entry in recentTile(entry) }
        }
        .padding(.vertical, 8)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
      }
    } else {
      ForEach(matchingEntries, id: \.self) { entry in
        VStack(alignment: .leading, spacing: 4) {
          recentListRow(entry)
          rowActionsPanel(entry)
        }
        .listRowBackground(theme.surface)
        .listRowSeparator(showFileRowDividers ? .visible : .hidden)
        .listRowSeparatorTint(theme.divider)
      }
    }
  }

  private func sortOption(
    _ criterion: RecentsCollectionSort, ascending: Bool, label: LocalizedStringKey
  ) -> some View {
    Button {
      guard available, scenePhase == .active, !model.busy else { return }
      shownActions = nil
      sort = criterion
      sortAscending = ascending
    } label: {
      if sort == criterion && sortAscending == ascending {
        Label(label, systemImage: "checkmark")
      } else {
        Text(label)
      }
    }
  }

  private func clearSearch() {
    shownActions = nil
    query = ""
    searchPresented = false
  }

  @ViewBuilder private func recentIcon(_ entry: RecentFileLocator, tile: Bool) -> some View {
    let fallback = Image(systemName: tile ? "doc.text" : "clock")
      .accessibilityHidden(true)
    if !store.isUITest, available, scenePhase == .active,
      let record = RecentSavedCopy.thumbnailRecord(
        for: entry, among: model.entries, account: context.account, records: library.offline)
    {
      let condensed = fileDisplayPreferences.layout == .condensed
      OfflineImageThumbnail(
        record: record, thumbnails: thumbnails,
        width: tile ? 80 : (condensed ? 24 : 34), height: tile ? 48 : (condensed ? 21 : 26)
      ) { fallback }
    } else {
      fallback
    }
  }

  @ViewBuilder private func recentListRow(_ entry: RecentFileLocator) -> some View {
    HStack(spacing: 4) {
      Button {
        open(entry)
      } label: {
        HStack(spacing: 8) {
          recentIcon(entry, tile: false)
          VStack(alignment: .leading, spacing: fileDisplayPreferences.layout == .condensed ? 1 : 4)
          {
            Text(fileDisplay.name(entry.name, isFolder: false)).foregroundStyle(.primary)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityLabel(Text(verbatim: entry.name))
            openedDate(entry)
            if onOpen == nil {
              Text("Show in folder").font(.caption).foregroundStyle(theme.mutedText)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(model.busy)
      .accessibilityIdentifier("recents.open-file")
      .contextMenu { recentActions(entry) }
      rowActions(entry)
    }
  }

  private func recentTile(_ entry: RecentFileLocator) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .top, spacing: 4) {
        Button {
          open(entry)
        } label: {
          VStack(alignment: .leading, spacing: 6) {
            recentIcon(entry, tile: true)
              .font(.title2)
              .foregroundStyle(theme.fileIcon)
              .frame(maxWidth: .infinity, minHeight: 48, alignment: .center)
              .accessibilityHidden(true)
            Text(fileDisplay.name(entry.name, isFolder: false))
              .foregroundStyle(.primary)
              .lineLimit(textSize.isAccessibilitySize ? nil : 3)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityLabel(Text(verbatim: entry.name))
            openedDate(entry)
            if onOpen == nil {
              Text("Show in folder").font(.caption).foregroundStyle(theme.mutedText)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
        .accessibilityIdentifier("recents.open-file")
        .contextMenu { recentActions(entry) }
        rowActions(entry)
      }
      rowActionsPanel(entry)
    }
    .padding(12)
    .frame(maxWidth: .infinity, minHeight: 164, alignment: .topLeading)
    .background { RaiunFileTileSurface().clipShape(.rect(cornerRadius: 14)) }
  }

  private func openedDate(_ entry: RecentFileLocator) -> some View {
    Text(entry.openedAt.formatted(date: .abbreviated, time: .shortened))
      .font(.caption).foregroundStyle(theme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func rowActions(_ entry: RecentFileLocator) -> some View {
    let expanded = shownActions == entry
    return Button {
      guard canUseRowActions, visibleEntries.contains(entry) else { return }
      shownActions = expanded ? nil : entry
    } label: {
      Image(systemName: expanded ? "chevron.up" : "ellipsis")
        .font(.body.weight(.semibold))
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .accessibilityLabel("Actions for \(entry.name)")
    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    .accessibilityIdentifier("recents.row.actions")
    .disabled(!canUseRowActions)
  }

  @ViewBuilder private func rowActionsPanel(_ entry: RecentFileLocator) -> some View {
    if shownActions == entry && canUseRowActions {
      VStack(alignment: .leading, spacing: 4) {
        recentActions(entry, inline: true)
        Button("Close actions") { shownActions = nil }
      }
      .buttonStyle(BrowserToolbarButtonStyle())
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(8)
      .background(theme.surface, in: RoundedRectangle(cornerRadius: 12))
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("recents.row.actions-panel")
    }
  }

  @ViewBuilder private func recentActions(_ entry: RecentFileLocator, inline: Bool = false)
    -> some View
  {
    if onOpen != nil {
      Button("Show in folder", systemImage: "folder") {
        if !inline || canDispatchRowAction(entry) { show(entry) }
      }
      .disabled(model.busy)
    }
    if canOfferSavedCopy(for: entry) {
      Button("Open saved copy", systemImage: "doc") {
        guard !inline || canDispatchRowAction(entry) else { return }
        start { openSavedCopy(entry) }
      }
      .disabled(model.busy)
    }
    Button("Remove from Recents", systemImage: "minus.circle") {
      guard !inline || canDispatchRowAction(entry) else { return }
      start { await store.forgetRecent(entry, context: context) }
    }
    .disabled(model.busy)
  }

  private func canDispatchRowAction(_ entry: RecentFileLocator) -> Bool {
    shownActions == entry && canUseRowActions && visibleEntries.contains(entry)
  }

  private func open(_ entry: RecentFileLocator) {
    guard let onOpen else {
      show(entry)
      return
    }
    guard scenePhase == .active, let sceneID else { return }
    start { await store.prepareRecentOpen(entry, context: context, scene: sceneID, accept: onOpen) }
  }

  private func show(_ entry: RecentFileLocator) {
    start {
      if await store.showRecent(entry, context: context) {
        onLocated()
        if showsClose { dismiss() }
      }
    }
  }

  private func canOfferSavedCopy(for entry: RecentFileLocator) -> Bool {
    guard !store.isUITest, available, scenePhase == .active, let account = store.selectedAccount,
      let sceneID, store.appLock.ownerSceneRevision(sceneID) != nil
    else { return false }
    return RecentSavedCopy.uniqueRecord(for: entry, account: account, records: library.offline)
      != nil
  }

  private func savedCopyScopeIsCurrent(_ scope: RecentSavedCopyScope) -> Bool {
    guard savedCopyScope?.id == scope.id, context.id == scope.contextID, available,
      scenePhase == .active, sceneID == scope.scene, let account = store.selectedAccount,
      store.appLock.ownerSceneRevision(scope.scene) == scope.sceneRevision,
      store.appLock.accepts(scope.admission),
      RecentSavedCopy.remainsCurrent(scope.locator, among: model.entries)
    else { return false }
    return RecentSavedCopy.uniqueRecord(
      for: scope.locator, account: account, records: library.offline)
      == scope.record
  }

  private func openSavedCopy(_ entry: RecentFileLocator) {
    guard !Task.isCancelled, !store.isUITest, savedCopyPreview?.isFinished != false,
      available, model.entries.contains(entry), scenePhase == .active,
      let sceneID, let sceneRevision = store.appLock.ownerSceneRevision(sceneID),
      let admission = try? store.appLock.captureAdmission(), let account = store.selectedAccount,
      let record = RecentSavedCopy.uniqueRecord(
        for: entry, account: account, records: library.offline)
    else {
      savedCopyFailure = .unavailable
      return
    }
    let scope = RecentSavedCopyScope(
      contextID: context.id, scene: sceneID, sceneRevision: sceneRevision, admission: admission,
      locator: entry, record: record)
    savedCopyScope = scope
    do {
      savedCopyPreview = try store.presentLocalPreview(
        record, scopedHost: showsClose ? savedCopyHost : nil
      ) {
        savedCopyScopeIsCurrent(scope)
      }
      savedCopyFailure = nil
    } catch {
      savedCopyScope = nil
      savedCopyFailure = .cannotOpen
    }
  }

  private func revokeSavedCopyScope() {
    savedCopyScope = nil
    savedCopyFailure = nil
    if let savedCopyPreview {
      self.savedCopyPreview = nil
      store.localPreview.dismiss(savedCopyPreview)
    }
  }

  private func reload() {
    start { await store.loadRecents(context: context) }
  }

  private func start(_ operation: @escaping @MainActor () async -> Void) {
    shownActions = nil
    actionTask?.cancel()
    let ticket = UUID()
    actionID = ticket
    actionTask = Task {
      await operation()
      if actionID == ticket { actionTask = nil }
    }
  }
}
