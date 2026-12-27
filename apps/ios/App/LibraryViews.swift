import RaiunCore
import SwiftUI

struct OfflineView: View {
  private let openDraftFolder: (() -> Void)?
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dynamicTypeSize) private var textSize
  @StateObject private var offlineThumbnails = BrowserThumbnails()
  @State private var query = ""
  @State private var sort: OfflineFileSort = .name
  @State private var ascending = true
  private var fileDisplayPreferences = BrowserFileDisplayPreferences()
  @AppStorage(FileListAppearance.dividersKey)
  private var showFileRowDividers = FileListAppearance.dividersDefault
  @State private var shownFileActions: OfflineRecord?
  @State private var pendingRemoval: OfflineRecord?
  @State private var review: DownloadReview?
  @State private var pendingBatch: DownloadReview?
  @State private var removalResult: OfflineDownloadRemovalResult?
  @State private var refreshAccess: SavedDownloadRefreshAccess?
  @State private var refreshTask: Task<Void, Never>?
  @State private var refreshOutcome: SavedDownloadRefreshOutcome?

  private struct DownloadReview {
    let accountID: String
    let generation: UUID
    let scene: AppLockSceneState.ID
    let sceneRevision: UUID
    let admission: AppLockController.Admission
    var selection = OfflineDownloadSelection()
  }
  private let itemActionsSize: CGFloat = 44

  @State private var savedDraftHandoff: SavedDraftHandoff?
  @State private var textDraftAccess: NewTextDraftAccess?
  @State private var showTextDraftError = false
  @State private var noteAccess: LocalOCNoteAccess?
  @State private var showLocalNoteError = false
  @State private var showTemporaryFiles = false
  @State private var folderPinsContext: AccountSearchContext?

  init(openDraftFolder: (() -> Void)? = nil) {
    self.openDraftFolder = openDraftFolder
  }

  var body: some View {
    observedLibrary
  }

  @ViewBuilder private var libraryContent: some View {
    let records = visibleRecords
    Group {
      if library.offline.isEmpty {
        VStack(alignment: .leading, spacing: 16) {
          storageReview.padding(.horizontal)
          ContentUnavailableView(
            "No files saved offline", systemImage: "arrow.down.circle",
            description: Text(
              "Choose Save offline from a file’s details. Saved files belong to the selected account."
            ))
        }
        .accessibilityIdentifier("screen.offline")
      } else {
        List {
          Section {
            storageReview
              .listRowBackground(theme.surface)
              .listRowSeparator(.hidden)
            OfflineFileControls(
              query: $query, sort: $sort, ascending: $ascending,
              layout: fileDisplayPreferences.$layout
            )
            .listRowBackground(theme.surface)
            .listRowSeparator(.hidden)
          }
          if records.isEmpty {
            ContentUnavailableView.search(text: query)
              .listRowBackground(Color.clear)
          } else if fileDisplayPreferences.layout == .tiles {
            LazyVGrid(
              columns: textSize.isAccessibilitySize
                ? [GridItem(.flexible())]
                : [GridItem(.flexible()), GridItem(.flexible())],
              alignment: .leading, spacing: 12
            ) {
              ForEach(records) { record in
                offlineTile(record)
                  .padding(8)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .background { RaiunFileTileSurface().clipShape(.rect(cornerRadius: 12)) }
              }
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .accessibilityIdentifier("offline.grid")
          } else {
            ForEach(records) { record in
              VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                  offlineButton(record)
                  if review == nil { offlineActionsButton(record) }
                }
                offlineActionsPanel(record)
              }
              .listRowBackground(theme.surface)
              .listRowSeparator(showFileRowDividers ? .visible : .hidden)
              .listRowSeparatorTint(theme.divider)
            }
          }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier("screen.offline")
      }
    }
  }

  private var libraryNavigation: some View {
    libraryContent
      .safeAreaInset(edge: .bottom, spacing: 0) {
        offlineRemovalConfirmation
      }
      .background {
        if scenePhase == .active && store.contentIsReady && !store.recoveryRequired
          && !store.recoveryInProgress, let account = store.selectedAccount,
          library.isAccountAdmitted(account.id)
        {
          RaiunWallpaperCanvas()
        } else {
          theme.canvas
        }
      }
      .navigationTitle("Offline")
      .toolbar {
        if store.selectedAccount != nil && !store.isUITest {
          ToolbarItem(placement: .topBarTrailing) {
            Menu("Offline actions", systemImage: "ellipsis.circle") {
              Button("Drafts", systemImage: "doc.text") { openTextDrafts() }
                .accessibilityIdentifier("offline.text-drafts")
              Button("Open local note", systemImage: "note.text") { openLocalNote() }
                .accessibilityIdentifier("offline.open-local-note")
              Button("Temporary local files", systemImage: "tray") {
                guard scenePhase == .active, let sceneID,
                  store.appLock.ownerSceneRevision(sceneID) != nil
                else { return }
                showTemporaryFiles = true
              }
              .accessibilityIdentifier("offline.temporary-files")
            }
            .accessibilityIdentifier("offline.actions")
            .disabled(
              scenePhase != .active || !store.contentIsReady || store.recoveryRequired
                || store.recoveryInProgress)
          }
        }
      }
  }

  private var libraryEditorSheets: some View {
    libraryNavigation
      .sheet(item: $savedDraftHandoff) { ReceiveDraftView(saved: $0) }
      .sheet(item: $textDraftAccess) { access in
        LocalTextDraftsView(access: access, openDraftFolder: openDraftFolder)
      }
      .sheet(item: $noteAccess) { LocalOCNoteView(access: $0) }
      .sheet(item: $folderPinsContext) { OfflineFolderPinsView(context: $0) }
      .sheet(isPresented: $showTemporaryFiles) {
        NavigationStack {
          TemporaryFilesSettingsView(previews: store.onlinePreview)
            .toolbar {
              ToolbarItem(placement: .cancellationAction) {
                Button("Close") { showTemporaryFiles = false }
              }
            }
        }
      }
  }

  private var libraryPresentations: some View {
    libraryEditorSheets
      .alert(
        "Downloaded files",
        isPresented: showsRemovalResult
      ) {
        Button("Close", role: .cancel) { removalResult = nil }
      } message: {
        if let result = removalResult {
          Text("Removed \(result.removed) of \(result.removed + result.notRemoved) downloads.")
          if result.notRemoved > 0 {
            Text("Refresh the list and try again.")
          }
        }
      }
      .confirmationDialog(
        "Remove selected downloads?",
        isPresented: showsBatchRemoval,
        presenting: pendingBatch
      ) { batch in
        Button("Remove downloads", role: .destructive) { removeSelectedDownloads(batch) }
      } message: { batch in
        Text("\(batch.selection.records.count) selected")
        Text("Remove the selected saved copies from this device.")
      }
      .alert("Drafts", isPresented: $showTextDraftError) {
        Button("Close", role: .cancel) {}
      } message: {
        Text(LocalTextDraftsView.listFailure)
      }
      .alert("Local note", isPresented: $showLocalNoteError) {
        Button("Close", role: .cancel) {}
      } message: {
        Text("This local note could not be opened.")
      }
  }

  private var observedLibrary: some View {
    libraryPresentations
      .onDisappear {
        offlineThumbnails.invalidate()
        clearDownloadReview()
        clearSavedDownloadRefresh()
      }
      .onChange(of: sceneID) { _, _ in
        offlineThumbnails.invalidate()
        clearDownloadReview()
        clearSavedDownloadRefresh()
        showTemporaryFiles = false
        folderPinsContext = nil
      }
      .onChange(of: store.selectedAccount) { _, _ in
        offlineThumbnails.invalidate()
        query = ""
        clearDownloadReview()
        clearSavedDownloadRefresh()
      }
      .onChange(of: library.offline) { _, records in
        offlineThumbnails.invalidate()
        pendingBatch = nil
        review?.selection.retainExisting(records)
        if let shownFileActions, !records.contains(shownFileActions) { closeFileActions() }
      }
      .onChange(of: query) { _, _ in
        if let shownFileActions, !visibleRecords.contains(shownFileActions) { closeFileActions() }
      }
      .onChange(of: canUseOfflineActions) { _, canUseActions in
        if !canUseActions { closeFileActions() }
      }
      .onChange(of: store.contentIsReady) { _, ready in
        if !ready {
          offlineThumbnails.invalidate()
          clearDownloadReview()
          clearSavedDownloadRefresh()
          showTemporaryFiles = false
          folderPinsContext = nil
        }
      }
      .onChange(of: store.recoveryRequired) { _, _ in offlineThumbnails.invalidate() }
      .onChange(of: store.recoveryInProgress) { _, _ in offlineThumbnails.invalidate() }
      .onChange(of: store.contextGeneration) { _, _ in
        offlineThumbnails.invalidate()
        query = ""
        clearDownloadReview()
        clearSavedDownloadRefresh()
        clearTextDrafts()
        noteAccess = nil
        showLocalNoteError = false
        showTemporaryFiles = false
        folderPinsContext = nil
      }
      .onChange(of: scenePhase) { _, phase in
        if phase != .active {
          offlineThumbnails.invalidate()
          query = ""
          clearDownloadReview()
          clearSavedDownloadRefresh()
          clearTextDrafts()
          showLocalNoteError = false
          showTemporaryFiles = false
          folderPinsContext = nil
        }
      }
  }

  private var showsRemovalResult: Binding<Bool> {
    Binding(get: { removalResult != nil }, set: { if !$0 { removalResult = nil } })
  }

  private var showsBatchRemoval: Binding<Bool> {
    Binding(get: { pendingBatch != nil }, set: { if !$0 { pendingBatch = nil } })
  }

  private func removeSingleDownload(_ record: OfflineRecord) {
    guard pendingRemoval == record else { return }
    closeFileActions()
    guard canUseOfflineActions, visibleRecords.contains(record) else { return }
    library.removeOffline(record)
  }

  private var visibleRecords: [OfflineRecord] {
    let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return sort.ordered(
      library.offline.filter { name.isEmpty || $0.item.name.localizedStandardContains(name) },
      ascending: ascending)
  }

  private var offlineDisplay: BrowserFileDisplay {
    var display = fileDisplayPreferences.options
    // Offline keeps every saved record visible regardless of the browser hidden-file filter.
    display.showHidden = true
    return display
  }

  private func offlineTile(_ record: OfflineRecord) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      ZStack(alignment: .topTrailing) {
        offlineButton(record)
        if review == nil { offlineActionsButton(record) }
      }
      offlineActionsPanel(record)
    }
  }

  private func offlineButton(_ record: OfflineRecord) -> some View {
    Button {
      if var selection = review {
        guard reviewIsCurrent(selection) else {
          clearDownloadReview()
          return
        }
        selection.selection.toggle(record, accountID: selection.accountID)
        review = selection
        return
      }
      if record.item.name.lowercased().hasSuffix(".raiundraft") {
        guard canUseOfflineActions, savedDraftHandoff == nil else { return }
        if let selection = SavedDraftHandoff(record: record, scene: sceneID, store: store) {
          savedDraftHandoff = selection
        } else {
          library.message = String(
            localized:
              "Open this encrypted draft from the top level of Personal on the original account.")
        }
        return
      }
      do {
        try store.presentLocalPreview(record)
      } catch let error as LocalPreviewError {
        library.message = error.localizedDescription
      } catch let error as AccountRecentsError {
        library.message = error.localizedDescription
      } catch {
        library.message =
          "This saved file could not be opened. Unlock your device and try again."
      }
    } label: {
      VStack(alignment: .leading, spacing: 4) {
        if review != nil {
          Image(
            systemName: review?.selection.records.contains(record) == true
              ? "checkmark.circle.fill" : "circle"
          )
          .foregroundStyle(theme.accent)
          .accessibilityHidden(true)
        }
        if fileDisplayPreferences.layout == .tiles {
          offlineTileLabel(record)
        } else {
          FileRow(
            item: record.item, display: offlineDisplay,
            condensed: fileDisplayPreferences.layout == .condensed,
            offlineThumbnail: OfflineImageThumbnailAccess.isCandidate(record)
              ? OfflineImageThumbnailSource(record: record, thumbnails: offlineThumbnails) : nil)
        }
        if fileDisplayPreferences.layout != .condensed {
          Text("Saved \(record.savedAt.formatted(date: .abbreviated, time: .omitted))")
            .font(.caption).foregroundStyle(theme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(review?.selection.records.contains(record) == true ? .isSelected : [])
    .contextMenu {
      if review == nil { offlineActions(record) }
    }
  }

  private func offlineActionsButton(_ record: OfflineRecord) -> some View {
    let expanded = shownFileActions == record
    return Button {
      closeFileActions()
      if !expanded && canUseOfflineActions && library.offline.contains(record) {
        shownFileActions = record
      }
    } label: {
      Label("Actions", systemImage: expanded ? "chevron.up" : "ellipsis.circle")
        .labelStyle(.iconOnly)
        .frame(width: itemActionsSize, height: itemActionsSize)
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .accessibilityLabel("Actions for \(record.item.name)")
    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    .accessibilityIdentifier("offline.item-actions.\(record.id)")
    .disabled(!canUseOfflineActions)
  }

  @ViewBuilder private func offlineActionsPanel(_ record: OfflineRecord) -> some View {
    if shownFileActions == record && pendingRemoval == nil && canUseOfflineActions {
      VStack(alignment: .leading, spacing: 4) {
        offlineActions(record)
        Button("Close actions", action: closeFileActions)
      }
      .buttonStyle(BrowserToolbarButtonStyle())
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(8)
      .background(theme.surface, in: RoundedRectangle(cornerRadius: 12))
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("offline.file-actions-panel")
    }
  }

  @ViewBuilder private var offlineRemovalConfirmation: some View {
    if canUseOfflineActions, let record = pendingRemoval, visibleRecords.contains(record) {
      let buttonLayout =
        textSize.isAccessibilitySize
        ? AnyLayout(VStackLayout(spacing: 4))
        : AnyLayout(HStackLayout(spacing: 8))
      VStack(alignment: .leading, spacing: 4) {
        Text("Remove downloaded file?")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Text(verbatim: record.item.name)
          .font(.subheadline)
          .lineLimit(2)
        Text("This removes the saved copy from this device. The server file stays available.")
          .font(.caption)
          .foregroundStyle(theme.mutedText)
        buttonLayout {
          Button(role: .cancel, action: closeFileActions) {
            Text("Cancel").frame(maxWidth: .infinity, minHeight: 44)
          }
          Button(role: .destructive, action: { removeSingleDownload(record) }) {
            Text("Remove download")
              .multilineTextAlignment(.center)
              .frame(maxWidth: .infinity, minHeight: 44)
          }
          .accessibilityIdentifier("offline.confirm-remove-download")
        }
        .buttonStyle(.bordered)
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      .background(theme.surface)
      .overlay(alignment: .top) {
        Divider().overlay(theme.divider).allowsHitTesting(false)
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("offline.remove-download-confirmation")
    }
  }

  private var canUseOfflineActions: Bool {
    review == nil && scenePhase == .active && store.contentIsReady
      && !store.recoveryRequired && !store.recoveryInProgress
  }

  private func requestDownloadRemoval(_ record: OfflineRecord) {
    guard canUseOfflineActions, visibleRecords.contains(record) else { return }
    shownFileActions = record
    pendingRemoval = record
  }

  private func closeFileActions() {
    shownFileActions = nil
    pendingRemoval = nil
  }

  @ViewBuilder private func offlineActions(_ record: OfflineRecord) -> some View {
    if !store.isUITest {
      Button("Refresh saved copy", systemImage: "arrow.clockwise") {
        startSavedDownloadRefresh(record)
      }
      .disabled(refreshAccess != nil || scenePhase != .active)
      .accessibilityIdentifier("offline.refresh-saved-copy")
    }
    Button("Remove download", systemImage: "trash", role: .destructive) {
      requestDownloadRemoval(record)
    }
    .accessibilityIdentifier("offline.remove-download")
  }

  private func offlineTileLabel(_ record: OfflineRecord) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(verbatim: offlineDisplay.name(for: record.item))
        .font(.callout)
        .foregroundStyle(.primary)
        .lineLimit(textSize.isAccessibilitySize ? nil : 3)
        .accessibilityLabel(Text(verbatim: record.item.name))
        .padding(.trailing, review == nil ? itemActionsSize : 0)
        .frame(minHeight: review == nil ? itemActionsSize : nil, alignment: .topLeading)
      Color.clear
        .aspectRatio(2, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: 112)
        .overlay {
          GeometryReader { geometry in
            let glyph = Image(systemName: "doc.fill")
              .font(.system(size: 32))
              .foregroundStyle(theme.fileIcon)
            Group {
              if OfflineImageThumbnailAccess.isCandidate(record) {
                OfflineImageThumbnail(
                  record: record, thumbnails: offlineThumbnails, width: geometry.size.width,
                  height: geometry.size.height
                ) { glyph }
              } else {
                glyph
              }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
          }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      BrowserFileMetadata(item: record.item, display: offlineDisplay)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(Rectangle())
  }

  private var storageReview: some View {
    let summary = OfflineDownloadSummary(library.offline)
    return VStack(alignment: .leading, spacing: 8) {
      Text("Saved downloads").font(.headline)
      LabeledContent("Files", value: summary.count.formatted())
      if let bytes = summary.knownBytes {
        LabeledContent(
          "Known size", value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
      } else {
        Text("Size unavailable")
      }
      if summary.unknownSizeCount > 0 { Text("Some file sizes are unavailable.").font(.caption) }
      if store.selectedAccount != nil && !store.isUITest {
        Button("Pinned folders", systemImage: "pin") {
          guard scenePhase == .active, let sceneID,
            store.appLock.ownerSceneRevision(sceneID) != nil
          else { return }
          folderPinsContext = store.searchContext()
        }
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
        .accessibilityValue(library.offlineFolderPins.count.formatted())
        .accessibilityIdentifier("offline.pinned-folders")
      }
      savedDownloadRefreshStatus
      if let review {
        Text("\(review.selection.records.count) selected")
        let layout =
          textSize.isAccessibilitySize
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
          : AnyLayout(HStackLayout(spacing: 12))
        layout {
          Button("Cancel selection") { clearDownloadReview() }
            .frame(minHeight: 44)
          Button("Remove downloads", role: .destructive) {
            guard reviewIsCurrent(review), !review.selection.records.isEmpty else { return }
            pendingBatch = review
          }
          .frame(minHeight: 44)
          .disabled(review.selection.records.isEmpty || !reviewIsCurrent(review))
          .accessibilityIdentifier("offline.remove-selected")
        }
        .buttonStyle(.borderless)
      } else {
        Button("Select downloads") { beginDownloadReview() }
          .frame(minHeight: 44)
          .disabled(
            library.offline.isEmpty || scenePhase != .active || !store.contentIsReady
              || store.recoveryRequired
              || store.recoveryInProgress
          )
          .accessibilityIdentifier("offline.select-downloads")
      }
    }
    .accessibilityIdentifier("offline.storage-review")
  }

  @ViewBuilder private var savedDownloadRefreshStatus: some View {
    if refreshAccess != nil {
      ProgressView("Checking saved copy…")
        .accessibilityIdentifier("offline.refresh-progress")
      Button("Cancel", role: .cancel) { clearSavedDownloadRefresh() }
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
        .accessibilityIdentifier("offline.refresh-cancel")
    } else if let refreshOutcome {
      Text(refreshMessage(for: refreshOutcome))
        .font(.callout)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("offline.refresh-result")
    }
  }

  private func refreshMessage(for outcome: SavedDownloadRefreshOutcome) -> LocalizedStringKey {
    switch outcome {
    case .unchanged: "The saved copy is up to date."
    case .updated: "Saved copy updated."
    case .failed: "Raiun could not update the saved copy."
    }
  }

  private func startSavedDownloadRefresh(_ record: OfflineRecord) {
    guard canUseOfflineActions, refreshAccess == nil, let sceneID,
      let request = try? SavedDownloadRefreshAccess(record: record, store: store, scene: sceneID)
    else { return }
    closeFileActions()
    refreshOutcome = nil
    refreshAccess = request
    refreshTask = Task {
      let outcome: SavedDownloadRefreshOutcome?
      do {
        outcome = try await store.refreshSavedDownload(request)
      } catch is CancellationError {
        outcome = nil
      } catch {
        outcome = .failed
      }
      guard refreshAccess?.id == request.id else { return }
      refreshOutcome = request.scopeIsCurrent(in: store) ? outcome : nil
      request.close()
      refreshAccess = nil
      refreshTask = nil
    }
  }

  private func clearSavedDownloadRefresh() {
    refreshAccess?.close()
    refreshAccess = nil
    refreshTask?.cancel()
    refreshTask = nil
    refreshOutcome = nil
  }

  private func beginDownloadReview() {
    guard scenePhase == .active, store.contentIsReady, !store.recoveryRequired,
      !store.recoveryInProgress, let account = store.selectedAccount,
      library.isAccountAdmitted(account.id), let sceneID,
      let revision = store.appLock.ownerSceneRevision(sceneID),
      let admission = try? store.appLock.captureAdmission()
    else { return }
    closeFileActions()
    removalResult = nil
    review = DownloadReview(
      accountID: account.id, generation: store.contextGeneration, scene: sceneID,
      sceneRevision: revision, admission: admission)
  }

  private func reviewIsCurrent(_ review: DownloadReview) -> Bool {
    scenePhase == .active && store.contentIsReady && !store.recoveryRequired
      && !store.recoveryInProgress && store.selectedAccount?.id == review.accountID
      && store.contextGeneration == review.generation && sceneID == review.scene
      && store.appLock.ownerSceneRevision(review.scene) == review.sceneRevision
      && store.appLock.accepts(review.admission) && library.isAccountAdmitted(review.accountID)
  }

  private func removeSelectedDownloads(_ batch: DownloadReview) {
    guard reviewIsCurrent(batch), review?.selection.records == batch.selection.records else {
      clearDownloadReview()
      return
    }
    let result = library.removeOffline(
      batch.selection.records, accountID: batch.accountID, admission: batch.admission)
    review = nil
    pendingBatch = nil
    removalResult = result
  }

  private func clearDownloadReview() {
    review = nil
    pendingBatch = nil
    closeFileActions()
    removalResult = nil
  }

  private func openTextDrafts() {
    guard scenePhase == .active else { return }
    do {
      let access = try store.openLocalTextDrafts(ownerScene: sceneID)
      guard store.isLocalTextDraftAccessCurrent(access) else { return }
      textDraftAccess = access
    } catch {
      showTextDraftError = true
    }
  }

  private func openLocalNote() {
    guard scenePhase == .active else { return }
    do {
      noteAccess = try store.captureLocalOCNoteAccess(ownerScene: sceneID)
    } catch {
      showLocalNoteError = true
    }
  }

  private func clearTextDrafts() {
    showTextDraftError = false
    textDraftAccess = nil
  }
}

struct TransfersView: View {
  private let openCurrentFolderAdd: (@MainActor () -> Void)?
  @Environment(\.raiunTheme) private var theme
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @StateObject private var downloadRetry = OrdinaryFileBatchDownload()
  @State private var downloadRetryScope: TransferDownloadRetryScope?
  @State private var pendingCancellation: CancellationScope?
  @State private var historyClearTask: Task<Void, Never>?
  @State private var filters = TransferListFilters()
  @State private var filtersExpanded = false
  @State private var dateDraft: TransferDateDraft?
  @State private var textDraftAccess: NewTextDraftAccess?
  @State private var showTextDraftError = false

  private struct TransferDateDraft {
    var start: Date
    var end: Date
    let accountID: String
    let generation: UUID
  }
  @Environment(\.dynamicTypeSize) private var textSize

  init(openCurrentFolderAdd: (@MainActor () -> Void)? = nil) {
    self.openCurrentFolderAdd = openCurrentFolderAdd
  }

  private enum BulkAction: Equatable {
    case cancel, cancelConflicts, clear

    var label: LocalizedStringKey {
      switch self {
      case .cancel: "Stop active transfers"
      case .cancelConflicts: "Cancel upload conflicts"
      case .clear: "Clear finished history"
      }
    }

    var title: LocalizedStringKey {
      switch self {
      case .cancel: "Stop active transfers?"
      case .cancelConflicts: "Cancel upload conflicts?"
      case .clear: "Clear finished history?"
      }
    }
  }

  private struct CancellationScope {
    let id = UUID()
    let action: BulkAction
    let accountID: String
    let generation: UUID
    let admission: AppLockController.Admission
    let conflicts: FileLibrary.UploadConflictCancellation?
    let history: FileLibrary.HistoryClear?
    let active: Set<String>
    let accountLabel: String
    var count: Int { history?.count ?? conflicts?.count ?? active.count }

    var explanation: String {
      switch action {
      case .cancel:
        String(
          localized:
            "The server may have already saved an upload. Check its destination before trying again."
        )
      case .cancelConflicts:
        String(
          localized:
            "Mark uploads blocked by existing destination files as cancelled. They stay in transfer history until you clear them."
        )
      case .clear:
        String(
          localized:
            "Active transfers continue. Files and entries that need attention stay available.")
      }
    }
  }

  private var entries: [TransferEntry] {
    library.transfers.filter { $0.accountID == store.selectedAccount?.id }
  }

  private var canOpenCurrentFolderAdd: Bool {
    guard openCurrentFolderAdd != nil, scenePhase == .active, let sceneID,
      store.appLock.ownerSceneRevision(sceneID) != nil,
      let destination = store.folderDestination()
    else { return false }
    return store.folderDestinationIsCurrent(destination)
  }
  var body: some View {
    transferContent
      .background(theme.canvas)
      .safeAreaInset(edge: .bottom, spacing: 0) {
        VStack(spacing: 0) {
          cleanupAction
          uploadShortcut
        }
      }
      .navigationTitle("Transfers")
      .accessibilityIdentifier("screen.transfers")
      .toolbar { transferToolbar }
  }

  private var transferContent: some View {
    transferList
      .onChange(of: store.contextGeneration) { _, _ in
        clearPresentation()
        filters = TransferListFilters()
        filtersExpanded = false
      }
      .onChange(of: store.contentIsReady) { _, ready in
        if !ready {
          dateDraft = nil
          clearTextDrafts()
          cancelDownloadRetry()
        }
      }
      .onChange(of: sceneID) { _, _ in
        clearTextDrafts()
        cancelDownloadRetry()
      }
      .onChange(of: store.selectedAccount?.id) { _, _ in clearTextDrafts() }
      .onChange(of: downloadRetryIsCurrent) { _, current in
        if !current { cancelDownloadRetry() }
      }
      .onChange(of: scenePhase) { _, phase in
        if phase != .active { clearPresentation() }
      }
      .onDisappear { clearPresentation() }
      .sheet(item: $textDraftAccess) { LocalTextDraftsView(access: $0) }
      .alert("Drafts", isPresented: $showTextDraftError) {
        Button("Close", role: .cancel) {}
      } message: {
        Text(LocalTextDraftsView.listFailure)
      }
      .confirmationDialog(
        pendingCancellation?.action.title ?? "Stop active transfers?",
        isPresented: isPresentingCancellation,
        titleVisibility: .visible,
        presenting: pendingCancellation
      ) { scope in
        Button(scope.action.label, role: .destructive) { perform(scope) }
      } message: { scope in
        Text(
          "\(scope.accountLabel)\nTransfers across all filters · \(scope.count)\n\n\(scope.explanation)"
        )
      }
  }

  private var transferList: some View {
    let filtered = filteredEntries
    return VStack(spacing: 0) {
      if entries.isEmpty {
        ContentUnavailableView(
          "No transfers", systemImage: "arrow.up.arrow.down",
          description: Text("Uploads and downloads for this account will appear here."))
      } else {
        List {
          Section {
            transferFilters
              .listRowBackground(theme.canvas)
              .listRowSeparator(.hidden)
          }
          if filtered.isEmpty {
            ContentUnavailableView {
              Label("No matching transfers", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
              Text("Choose different filters to see this account’s transfers.")
            } actions: {
              Button("Reset filters") {
                filters = TransferListFilters()
                filtersExpanded = false
                dateDraft = nil
              }
              .accessibilityIdentifier("transfers.reset-filters")
            }
            .listRowBackground(theme.canvas)
            .listRowSeparator(.hidden)
          } else {
            transferSection("Active & queued", rows: filtered.filter { $0.status.isActive })
            transferSection(
              "Needs attention",
              rows: filtered.filter { TransferDownloadRetryPolicy.needsAttention($0) })
            transferSection(
              "History",
              rows: filtered.filter {
                !$0.status.isActive && !TransferDownloadRetryPolicy.needsAttention($0)
              })
          }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
      }
    }
  }

  @ViewBuilder private var cleanupAction: some View {
    if let accountID = store.selectedAccount?.id,
      library.pendingLocalRecoveryAccounts.contains(accountID)
    {
      Button("Retry local cleanup") {
        library.retryLocalCleanup(accountID: accountID) {
          try UploadPickerCopies.shared.retryFailed(accountID: accountID)
        }
      }
      .buttonStyle(.borderedProminent)
      .accessibilityIdentifier("transfers.retry-local-cleanup")
      .padding()
    }
  }

  @ViewBuilder private var uploadShortcut: some View {
    if canOpenCurrentFolderAdd, let openCurrentFolderAdd {
      Button("Upload files", systemImage: "plus", action: openCurrentFolderAdd)
        .labelStyle(.iconOnly)
        .font(.system(size: 22, weight: .medium))
        .foregroundStyle(theme.canvas)
        .frame(width: 56, height: 56)
        .background(theme.accent, in: RoundedRectangle(cornerRadius: 16))
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .buttonStyle(.plain)
        .accessibilityIdentifier("transfers.upload-files")
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
  }

  @ToolbarContentBuilder private var transferToolbar: some ToolbarContent {
    ToolbarItem(placement: .topBarTrailing) {
      if store.selectedAccount != nil && !store.isUITest {
        Button("Drafts", systemImage: "doc.text") { openTextDrafts() }
          .disabled(
            scenePhase != .active || sceneID == nil || !store.contentIsReady
              || store.recoveryRequired || store.recoveryInProgress
          )
          .accessibilityIdentifier("transfers.text-drafts")
      }
    }
    ToolbarItem(placement: .topBarTrailing) {
      let canStop = entries.contains(where: { $0.status.isActive })
      let canClear = entries.contains(where: { $0.canClearHistory })
      let canCancelConflicts =
        store.selectedAccount.map {
          library.hasCancellableUploadConflicts(accountID: $0.id)
        } ?? false
      if canStop || canClear || canCancelConflicts {
        Menu {
          if canStop {
            Button("Stop active transfers", systemImage: "xmark.circle") { confirm(.cancel) }
              .accessibilityIdentifier("transfers.cancel-active")
          }
          if canCancelConflicts {
            Button("Cancel upload conflicts", systemImage: "exclamationmark.circle") {
              confirm(.cancelConflicts)
            }
            .accessibilityIdentifier("transfers.cancel-upload-conflicts")
          }
          if canClear {
            Button("Clear finished history", systemImage: "trash") { confirm(.clear) }
              .accessibilityIdentifier("transfers.clear")
          }
        } label: {
          Label("Transfer actions", systemImage: "ellipsis.circle")
        }
        .disabled(historyClearTask != nil)
        .accessibilityIdentifier("transfers.actions")
      }
    }
  }

  private var isPresentingCancellation: Binding<Bool> {
    Binding(
      get: { pendingCancellation != nil },
      set: { if !$0 { pendingCancellation = nil } })
  }

  private var filteredEntries: [TransferEntry] {
    let now = Date()
    let calendar = Calendar.current
    return entries.filter { filters.matches($0, now: now, calendar: calendar) }
  }

  private func openTextDrafts() {
    guard scenePhase == .active else { return }
    do {
      let access = try store.openLocalTextDrafts(ownerScene: sceneID)
      guard store.isLocalTextDraftAccessCurrent(access) else { return }
      textDraftAccess = access
    } catch {
      showTextDraftError = true
    }
  }

  private func clearTextDrafts() {
    showTextDraftError = false
    textDraftAccess = nil
  }

  private var transferFilters: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let account = store.selectedAccount {
        Text(account.displayName).font(.subheadline).fontWeight(.semibold)
          .fixedSize(horizontal: false, vertical: true)
        Text(account.server.host ?? "").font(.caption).foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
      }
      DisclosureGroup(isExpanded: $filtersExpanded) {
        LazyVGrid(
          columns: textSize.isAccessibilitySize
            ? [GridItem(.flexible())] : [GridItem(.flexible()), GridItem(.flexible())],
          alignment: .leading, spacing: 8
        ) {
          filterPicker("Direction", selection: $filters.direction, id: "direction")
          filterPicker("File type", selection: $filters.fileType, id: "type")
          filterPicker("Status", selection: $filters.status, id: "status")
          Menu {
            ForEach(TransferListFilters.DateRange.allCases, id: \.self) { choice in
              Button {
                if choice == .custom {
                  beginDateDraft()
                } else {
                  filters.date = choice
                  dateDraft = nil
                }
              } label: {
                if filters.date == choice {
                  Label(choice.label, systemImage: "checkmark")
                } else {
                  Text(choice.label)
                }
              }
            }
          } label: {
            Text(filters.date.label)
              .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          }
          .accessibilityLabel("Date started")
          .accessibilityValue(Text(filters.date.label))
          .accessibilityIdentifier("transfers.filter.date")
        }
        if let draft = dateDraft {
          customDateEditor(draft)
        } else if filters.date == .custom, let start = filters.customStart,
          let end = filters.customEnd
        {
          (Text(start, style: .date) + Text(verbatim: " – ") + Text(end, style: .date))
            .font(.caption).foregroundStyle(theme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
        }
        Text(
          "Transfer actions include items hidden by these filters."
        )
        .font(.caption).foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
      } label: {
        Label("Filters", systemImage: "line.3.horizontal.decrease.circle")
          .frame(minHeight: 44)
          .accessibilityIdentifier("transfers.filters")
      }
      if !filtersExpanded && !activeTransferFilterLabels.isEmpty {
        activeTransferFilters
      }
    }
    .padding(.horizontal).padding(.vertical, 8)
  }

  private var activeTransferFilterLabels: [LocalizedStringKey] {
    [
      filters.direction == .all ? nil : filters.direction.label,
      filters.fileType == .all ? nil : filters.fileType.label,
      filters.status == .all ? nil : filters.status.label,
      filters.date == .all ? nil : filters.date.label,
    ].compactMap { $0 }
  }

  private var activeTransferFilters: some View {
    VStack(alignment: .leading, spacing: 4) {
      ForEach(Array(activeTransferFilterLabels.enumerated()), id: \.offset) { _, label in
        Text(label)
      }
      if filters.date == .custom, let start = filters.customStart, let end = filters.customEnd {
        Text("\(start, style: .date) – \(end, style: .date)")
      }
    }
    .font(.caption)
    .foregroundStyle(theme.mutedText)
    .accessibilityIdentifier("transfers.active-filters")
  }

  private func beginDateDraft() {
    guard dateDraft == nil else { return }
    guard scenePhase == .active, store.contentIsReady, let account = store.selectedAccount else {
      return
    }
    let today = Calendar.current.startOfDay(for: Date())
    dateDraft = TransferDateDraft(
      start: filters.customStart ?? today, end: filters.customEnd ?? today,
      accountID: account.id, generation: store.contextGeneration)
  }

  private func customDateEditor(_ draft: TransferDateDraft) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      DatePicker(
        "Start date",
        selection: Binding(
          get: { dateDraft?.start ?? draft.start }, set: { dateDraft?.start = $0 }),
        displayedComponents: .date
      )
      .datePickerStyle(.compact)
      .accessibilityIdentifier("transfers.filter.start-date")
      DatePicker(
        "End date",
        selection: Binding(
          get: { dateDraft?.end ?? draft.end }, set: { dateDraft?.end = $0 }),
        displayedComponents: .date
      )
      .datePickerStyle(.compact)
      .accessibilityIdentifier("transfers.filter.end-date")
      if Calendar.current.startOfDay(for: draft.start) > Calendar.current.startOfDay(for: draft.end)
      {
        Text("End date must be on or after start date.")
          .font(.caption).foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Button("Cancel") { dateDraft = nil }
          .accessibilityIdentifier("transfers.filter.date-cancel")
        Spacer()
        Button("Save") {
          guard scenePhase == .active, store.contentIsReady,
            store.contextGeneration == draft.generation,
            store.selectedAccount?.id == draft.accountID,
            filters.setCustomDates(start: draft.start, end: draft.end)
          else { return }
          dateDraft = nil
        }
        .disabled(
          Calendar.current.startOfDay(for: draft.start)
            > Calendar.current.startOfDay(for: draft.end)
        )
        .accessibilityIdentifier("transfers.filter.date-save")
      }
      .frame(minHeight: 44)
    }
  }

  private func filterPicker<Choice: TransferFilterChoice>(
    _ title: LocalizedStringKey, selection: Binding<Choice>, id: String
  ) -> some View {
    Picker(title, selection: selection) {
      ForEach(Array(Choice.allCases), id: \.self) { choice in
        Text(choice.label).tag(choice)
      }
    }
    .pickerStyle(.menu)
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    .accessibilityIdentifier("transfers.filter.\(id)")
  }

  @ViewBuilder
  private func transferSection(_ title: LocalizedStringKey, rows: [TransferEntry]) -> some View {
    if !rows.isEmpty {
      Section(title) {
        ForEach(rows) { entry in
          transferRow(entry)
        }
      }
    }
  }

  private func transferRow(_ entry: TransferEntry) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      FileRow(item: entry.item)
      HStack {
        Text(status(entry)).font(.subheadline)
        Spacer()
        if entry.status.isActive {
          Button("Cancel", role: .cancel) { library.cancel(entry.id) }
            .accessibilityLabel(
              "Cancel \(entry.transferDirection == .upload ? "upload" : "download") of \(entry.item.name)"
            )
        }
      }
      if TransferDownloadRetryPolicy.eligible(entry) {
        downloadRetryControls(entry)
      }
      if entry.status == .downloading {
        ProgressView(
          value: Double(entry.received), total: Double(max(entry.item.size ?? 1, 1))
        )
        .accessibilityLabel("Download progress")
      } else if entry.status == .preparing {
        if let total = entry.totalBytes {
          ProgressView(value: Double(entry.received), total: Double(max(total, 1)))
            .accessibilityLabel("Upload preparation progress")
        } else {
          ProgressView().accessibilityLabel("Preparing upload")
        }
      } else if entry.status == .uploading {
        if let progress = library.uploadProgress[entry.id], progress.total > 0 {
          ProgressView(value: Double(progress.sent), total: Double(progress.total))
            .accessibilityLabel("Upload bytes sent")
        } else {
          ProgressView().accessibilityLabel("Upload in progress")
        }
      }
      Text(byteSummary(entry))
        .font(.caption).foregroundStyle(.secondary)
    }
    .padding(.vertical, 4)
    .listRowBackground(theme.surface)
    .listRowSeparatorTint(theme.divider)
  }

  private var downloadRetryIsCurrent: Bool {
    guard let downloadRetryScope else { return false }
    return store.transferDownloadRetryIsCurrent(downloadRetryScope)
  }

  private func retryDownload(_ entry: TransferEntry) {
    guard scenePhase == .active, !downloadRetry.running, let sceneID else { return }
    do {
      let scope = try store.captureTransferDownloadRetry(entry, scene: sceneID)
      try downloadRetry.start(
        items: [scope.entry.item], driver: store.transferDownloadRetryDriver(scope),
        scopeID: scope.id)
      downloadRetryScope = scope
    } catch {
      library.message = String(
        localized: "The download could not be retried. Refresh the file and try again.")
    }
  }

  private func cancelDownloadRetry() {
    if let scope = downloadRetryScope {
      downloadRetry.cancel(scopeID: scope.id)
      downloadRetry.clearReport(scopeID: scope.id)
    }
    downloadRetryScope = nil
  }

  private func downloadRetryControls(_ entry: TransferEntry) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Button("Retry download", systemImage: "arrow.clockwise") { retryDownload(entry) }
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
        .disabled(
          TransferDownloadRetryPolicy.alreadySaved(entry, records: library.offline)
            || downloadRetry.running || historyClearTask != nil || scenePhase != .active
            || store.isUITest || !store.contentIsReady || store.recoveryRequired
            || store.recoveryInProgress
        )
        .accessibilityLabel("Retry download of \(entry.item.name)")
        .accessibilityIdentifier("transfers.retry-download.\(entry.id)")
      if let scope = downloadRetryScope, TransferDownloadRetryPolicy.same(scope.entry, entry),
        let report = downloadRetry.report, report.scopeID == scope.id
      {
        if downloadRetry.running {
          ProgressView("Retrying download…")
          Button("Cancel", role: .cancel) { downloadRetry.cancel(scopeID: scope.id) }
            .accessibilityLabel("Cancel retry of \(entry.item.name)")
            .buttonStyle(.borderless)
            .frame(minHeight: 44)
        } else if report.result.saved == 1 {
          Text("\(report.result.saved) of \(report.result.outcomes.count) saved offline")
        } else if report.result.cancelled == 1 {
          Text("Cancelled")
        } else {
          Text("The download could not be retried. Refresh the file and try again.")
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  private func confirm(_ action: BulkAction) {
    guard scenePhase == .active, store.contentIsReady, !store.recoveryRequired,
      !store.recoveryInProgress, let account = store.selectedAccount,
      let admission = try? store.appLock.captureAdmission()
    else { return }
    var history: FileLibrary.HistoryClear?
    if action == .clear {
      guard historyClearTask == nil, canClear(accountID: account.id),
        let capture = library.captureHistoryClear(accountID: account.id, admission: admission)
      else { return }
      history = capture
    }
    var active = Set<String>()
    if action == .cancel {
      active = Set(entries.filter { $0.status.isActive }.map(\.id))
      guard !active.isEmpty else { return }
    }
    var conflicts: FileLibrary.UploadConflictCancellation?
    if action == .cancelConflicts {
      guard historyClearTask == nil,
        let capture = library.captureUploadConflictCancellation(
          accountID: account.id, admission: admission)
      else { return }
      conflicts = capture
    }
    pendingCancellation = CancellationScope(
      action: action, accountID: account.id, generation: store.contextGeneration,
      admission: admission, conflicts: conflicts, history: history, active: active,
      accountLabel: [account.displayName, account.server.host].compactMap { $0 }.joined(
        separator: " · "))
  }

  private func perform(_ scope: CancellationScope) {
    guard pendingCancellation?.id == scope.id, scenePhase == .active, contextIsCurrent(scope)
    else { return }
    pendingCancellation = nil
    switch scope.action {
    case .cancel:
      library.cancelActiveTransfers(
        accountID: scope.accountID, admission: scope.admission, reviewed: scope.active)
    case .cancelConflicts:
      if historyClearTask == nil, let conflicts = scope.conflicts {
        library.cancelUploadConflicts(conflicts)
      }
    case .clear:
      guard historyClearTask == nil, canClear(accountID: scope.accountID),
        let request = scope.history
      else { return }
      historyClearTask = Task {
        await library.clearHistory(request) {
          contextIsCurrent(scope) && !store.folderBackupRuns.running
        }
        if !Task.isCancelled { historyClearTask = nil }
      }
    }
  }

  private func contextIsCurrent(_ scope: CancellationScope) -> Bool {
    store.contentIsReady && !store.recoveryRequired && !store.recoveryInProgress
      && store.contextGeneration == scope.generation && store.selectedAccount?.id == scope.accountID
      && store.appLock.accepts(scope.admission)
  }

  private func canClear(accountID: String) -> Bool {
    if store.folderBackupRuns.running {
      library.message = String(localized: "Finish or stop the backup before clearing transfers.")
      return false
    }
    if library.pendingLocalRecoveryAccounts.contains(accountID) {
      library.message = String(localized: "Finish local cleanup before clearing transfers.")
      return false
    }
    return true
  }

  private func clearPresentation() {
    cancelDownloadRetry()
    dateDraft = nil
    pendingCancellation = nil
    clearTextDrafts()
    historyClearTask?.cancel()
    historyClearTask = nil
  }

  private func byteSummary(_ entry: TransferEntry) -> String {
    let bytes = ByteCountFormatter.string(fromByteCount: entry.received, countStyle: .file)
    guard entry.transferDirection == .upload else { return bytes }
    if entry.status == .uploading, let progress = library.uploadProgress[entry.id] {
      let sent = ByteCountFormatter.string(fromByteCount: progress.sent, countStyle: .file)
      let total = ByteCountFormatter.string(fromByteCount: progress.total, countStyle: .file)
      if progress.total > 0 {
        let percent =
          progress.sent == progress.total
          ? 100 : min(99, Int(Double(progress.sent) / Double(progress.total) * 100))
        return "\(sent) of \(total) sent (\(percent)%)"
      }
      return "\(sent) sent"
    }
    return entry.status == .completed ? "\(bytes) uploaded" : "\(bytes) prepared"
  }

  private func status(_ entry: TransferEntry) -> String {
    if entry.transferDirection == .upload {
      switch entry.status {
      case .preparing: return "Preparing upload"
      case .uploading:
        if let progress = library.uploadProgress[entry.id], progress.total > 0,
          progress.sent == progress.total
        {
          return "Waiting for server confirmation"
        }
        return "Uploading"
      case .completed: return "Upload complete"
      case .alreadyPresent: return "Already present in the destination"
      case .failed:
        if entry.isConfirmedUploadConflict {
          return String(localized: "A file with this name already exists in the destination.")
        }
        return "Upload failed — check the destination before trying again"
      case .cancelled:
        if entry.isConfirmedUploadConflict {
          return String(localized: "Upload conflict cancelled")
        }
        return "Upload cancelled — check the destination before trying again"
      case .interrupted: return "Upload interrupted — check the destination before trying again"
      case .downloading: return "Preparing upload"
      }
    }
    switch entry.status {
    case .preparing: return "Preparing"
    case .uploading: return "Uploading"
    case .downloading: return "Downloading"
    case .completed: return "Download complete"
    case .alreadyPresent: return "Already present"
    case .failed: return "Download failed — refresh the file and try again"
    case .cancelled: return "Cancelled"
    case .interrupted: return "Interrupted — refresh the file and try again"
    }
  }
}
