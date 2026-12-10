import RaiunCore
import SwiftUI

struct BrowserView: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.raiunCompactDrawerIsOpen) private var drawerOpen
  @AppStorage(RaiunChromeSurface.topBar.storageKey)
  private var topBarFinish = RaiunSurfaceFinish.opaque.rawValue
  private let showSavedItems: (@MainActor () -> Void)?
  private let openNavigationMenu: (@MainActor () -> Void)?
  private let clearQueryRequest: UUID?

  @EnvironmentObject private var store: AppStore
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var search = ""
  @State private var searchExpanded = false
  @State private var toolbarPresentation: BrowserToolbarPresentation?
  @State private var folderFilter: ScopedFolderQuickFilter?
  @State private var folderSort = BrowserFolderSort()
  @State private var newFolder = false
  @State private var folderName = ""
  @State private var pendingDelete: CloudItem?
  @State private var pendingRename: RenameTarget?
  @State private var uploadDestination: UploadDestination?
  @State private var scanDestination: OrdinaryFolderDestination?
  @State private var draftDestination: DraftDestination?
  @State private var backupDestination: OrdinaryFolderDestination?
  @State private var photoBackupDestination: OrdinaryFolderDestination?
  @State private var incomingShareDestination: OrdinaryFolderDestination?
  @State private var relocation: RelocationTarget?
  #if RAIUN_VAULT_LINKED
    @State private var vaultBrowser: EncryptedSpaceBrowser.Presentation?
  #endif
  @State private var accountSearch: AccountSearchContext?
  @State private var accountFavorites: AccountSearchContext?
  @State private var accountRecents: AccountSearchContext?
  @State private var accountNotifications: AccountSearchContext?
  @State private var notificationShares: AccountSearchContext?
  @State private var projectSpaceCreation: ProjectSpaceCreationAccess?
  @State private var projectSpacesToRefresh: ProjectSpaceCreationAccess?
  @State private var accountReceivedShares: AccountSearchContext?
  @State private var spaceMembers: SpaceMembersContext?
  @State private var spaceTrash: TrashContext?
  @State private var itemSharing: ItemSharingContext?
  @State private var fileVersions: FileVersionsContext?
  @StateObject private var versionPreview = FileVersionPreviewHandoff()
  @StateObject private var thumbnails = BrowserThumbnails()
  @StateObject private var fileCopyShare = BrowserFileCopyShare()
  @State private var itemActivity: FileActionsTarget?
  @State private var textEditing: FileActionsTarget?
  @State private var cloudNote: CloudOCNoteSelection?
  @State private var documentApps: FileActionsTarget?
  @State private var fileOpeningChoice: FileOpeningChoiceTarget?
  @State private var pendingFileOpeningChoice: PendingFileOpeningChoice?
  @AppStorage(FileOpeningPreferenceKey.text) private var askBeforeSharingText = false
  @AppStorage(FileOpeningPreferenceKey.pdf) private var askBeforeSharingPDF = false
  @AppStorage(FileOpeningPreferenceKey.image) private var askBeforeSharingImages = false
  private var fileDisplayPreferences = BrowserFileDisplayPreferences()
  @AppStorage(FileListAppearance.dividersKey)
  private var showFileRowDividers = FileListAppearance.dividersDefault
  @State private var detail: CloudItem?
  @State private var addAccount: AddAccountRequest?
  @State private var actions = FileActionsPresentation()
  @State private var inlineActions = AppLockFileActions()
  @FocusState private var searchFocused: Bool

  private struct AddAccountRequest: Identifiable {
    let id = UUID()
    var server: URL? = nil
    var prefersAppPassword = false
    var reauthorizing: SavedAccount? = nil
  }

  init(
    showSavedItems: (@MainActor () -> Void)? = nil,
    openNavigationMenu: (@MainActor () -> Void)? = nil,
    clearQueryRequest: UUID? = nil
  ) {
    self.showSavedItems = showSavedItems
    self.openNavigationMenu = openNavigationMenu
    self.clearQueryRequest = clearQueryRequest
  }

  private func showSharesFromNotification() {
    guard let context = notificationShares else { return }
    notificationShares = nil
    guard scenePhase == .active, let sceneID, store.receivedSharesAreCurrent(context, in: sceneID)
    else { return }
    accountReceivedShares = context
  }

  private func refreshAfterProjectSpaceSheet() {
    guard let access = projectSpacesToRefresh else { return }
    projectSpacesToRefresh = nil
    guard scenePhase == .active, store.projectSpaceRefreshIsCurrent(access) else { return }
    Task { @MainActor in
      guard scenePhase == .active, store.projectSpaceRefreshIsCurrent(access) else { return }
      await store.refreshSpaces()
    }
  }

  private var usesInlineActions: Bool { store.appLock.confirmedSettings?.enabled == true }

  private var fileDisplay: BrowserFileDisplay { fileDisplayPreferences.options }
  private var fileLayout: BrowserFileLayout { fileDisplayPreferences.layout }

  private var folderQuery: String {
    search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : search
  }

  private var currentFilterScope: FolderQuickFilterScope? {
    guard store.contentIsReady, let account = store.selectedAccount,
      let space = store.selectedSpace,
      let folder = store.folder
    else { return nil }
    return FolderQuickFilterScope(
      accessEpoch: store.appLock.presentationIdentity, accountID: account.id, spaceID: space.id,
      folder: Data(folder.absoluteString.utf8))
  }

  private var activeFolderFilter: FolderQuickFilter {
    if folderQuery.isEmpty, currentFilterScope == folderFilter?.scope, let folderFilter {
      return folderFilter.selection
    }
    return FolderQuickFilter()
  }

  private var emptyFolderTitle: LocalizedStringKey {
    folderQuery.isEmpty && !activeFolderFilter.isActive && store.items.isEmpty
      ? "This folder is empty" : "No matching files"
  }

  private var visibleItems: [CloudItem] {
    let display = fileDisplay
    let filter = activeFolderFilter
    let query = folderQuery
    let now = Date.now
    let matching = store.items.filter {
      display.includes($0, matching: query) && filter.includes($0, at: now)
    }
    return folderSort.sorted(matching) {
      .init(createdAt: $0.listedCreationDate, mimeType: $0.listedContentType)
    }
  }

  var body: some View {
    accountAndItemSheets
      .alert("New folder", isPresented: $newFolder) {
        TextField("Folder name", text: $folderName)
        Button("Cancel", role: .cancel) { folderName = "" }
        Button("Create") {
          let name = folderName
          folderName = ""
          Task { await store.createFolder(name: name) }
        }
      }
      .confirmationDialog(
        "Delete item?",
        isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
      ) {
        Button("Delete", role: .destructive) {
          if let item = pendingDelete {
            pendingDelete = nil
            Task { await store.remove(item) }
          }
        }
      } message: {
        Text("Delete “\(pendingDelete?.name ?? "")” from the server?")
      }
  }

  private var filesLayout: some View {
    VStack(spacing: 0) {
      topSearchBar
      if store.selectedSpace != nil {
        allSpacesButton
        folderBreadcrumb
      }
      browseToolbar
      if store.loading { ProgressView().padding(8).accessibilityLabel("Loading files") }
      OnlinePreviewStatusView(model: store.onlinePreview, accountID: store.selectedAccount?.id) {
        versionPreview.invalidate()
        store.cancelOnlinePreview()
      }
      if fileCopyShare.preparing {
        HStack {
          ProgressView("Preparing a copy…")
          Spacer()
          Button("Cancel", role: .cancel) { fileCopyShare.invalidate() }
            .frame(minHeight: 44)
        }
        .padding(.horizontal)
      }
      browseSurface
    }
    .background(alignment: .topTrailing) {
      BrowserFileCopyAnchor(model: fileCopyShare)
        .frame(width: 1, height: 1)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
    .background { RaiunWallpaperCanvas().ignoresSafeArea() }
  }

  private var browseSurface: some View {
    let visibleToolbar = toolbarPresentation.flatMap { presentation in
      currentToolbarScope == presentation.scope ? presentation : nil
    }
    return VStack(spacing: 0) {
      ZStack {
        browserContent.scrollDismissesKeyboard(.interactively)
          .opacity(visibleToolbar == nil ? 1 : 0)
          .allowsHitTesting(visibleToolbar == nil)
          .accessibilityHidden(visibleToolbar != nil)
        if let visibleToolbar {
          toolbarPanel(visibleToolbar)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      if usesCompactAdd && !searchFocused {
        compactAddButton
      }
    }
  }

  private var observedFiles: some View {
    filesLayout
      .navigationTitle(store.breadcrumbs.last.map { Text(verbatim: $0.name) } ?? Text("Spaces"))
      .navigationBarTitleDisplayMode(horizontalSizeClass == .compact ? .inline : .automatic)
      .opaqueNavigationBarOnModernIOS()
      .onReceive(store.objectWillChange) { _ in actions.dismiss() }
      .onChange(of: usesInlineActions) { _, inline in
        if inline {
          actions.dismiss()
          fileCopyShare.invalidate()
          fileOpeningChoice = nil
          pendingFileOpeningChoice = nil
        }
      }
      .modifier(AppLockFileActionsInvalidation(access: store.appLock, actions: $inlineActions))
      .onChange(of: search) { _, _ in
        inlineActions.clear()
        toolbarPresentation = nil
      }
      .onChange(of: drawerOpen) { _, open in
        if open {
          searchFocused = false
          toolbarPresentation = nil
        }
      }
      .onChange(of: clearQueryRequest) { _, _ in
        searchExpanded = false
        search = ""
        searchFocused = false
        toolbarPresentation = nil
      }
      .onChange(of: currentToolbarScope) { _, scope in
        if toolbarPresentation?.scope != scope { toolbarPresentation = nil }
      }
      .onChange(of: currentFilterScope) { _, scope in
        if folderFilter?.scope != scope { folderFilter = nil }
        searchFocused = false
        searchExpanded = false
        search = ""
      }
      .onChange(of: fileLayout) { _, _ in inlineActions.clear() }
      .onChange(of: store.selectedAccount?.id) { _, _ in folderSort = BrowserFolderSort() }
      .onChange(of: store.contextGeneration) { _, _ in
        fileCopyShare.invalidate()
        thumbnails.invalidate()
        notificationShares = nil
        projectSpaceCreation?.close()
        projectSpaceCreation = nil
        projectSpacesToRefresh = nil
        draftDestination = nil
        cloudNote = nil
        fileOpeningChoice = nil
        pendingFileOpeningChoice = nil
      }
      .onChange(of: scenePhase) { _, phase in
        if phase != .active {
          searchFocused = false
          toolbarPresentation = nil
          fileCopyShare.invalidate()
          actions.dismiss()
          versionPreview.invalidate()
          thumbnails.invalidate()
          notificationShares = nil
          projectSpaceCreation?.close()
          projectSpaceCreation = nil
          projectSpacesToRefresh = nil
          draftDestination = nil
          cloudNote = nil
          fileOpeningChoice = nil
          pendingFileOpeningChoice = nil
        }
      }
      .onDisappear {
        searchFocused = false
        toolbarPresentation = nil
        fileCopyShare.invalidate()
        actions.dismiss()
        // A departed history sheet cannot hand work to a departed Browser.
        versionPreview.invalidatePending()
        thumbnails.invalidate()
        fileOpeningChoice = nil
        pendingFileOpeningChoice = nil
      }
  }

  @ToolbarContentBuilder
  private var filesToolbar: some ToolbarContent {
    ToolbarItemGroup(placement: .keyboard) {
      Spacer()
      Button("Done") { searchFocused = false }
        .accessibilityLabel("Dismiss search keyboard")
    }
    ToolbarItemGroup(placement: .topBarLeading) {
      if store.selectedSpace != nil {
        Button {
          search = ""
          searchFocused = false
          Task { await store.goBack() }
        } label: {
          Label("Back", systemImage: "chevron.left")
        }
      }
    }
    ToolbarItemGroup(placement: .topBarTrailing) {
      if store.selectedSpace != nil {
        Button("Search account", systemImage: "magnifyingglass", action: openAccountSearch)
          .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
          .accessibilityIdentifier("files.search-account")
      } else if store.selectedAccount != nil {
        Button("Refresh", systemImage: "arrow.clockwise") {
          guard scenePhase == .active, !store.loading else { return }
          Task { await store.refreshSpaces() }
        }
        .disabled(
          scenePhase != .active || store.loading || store.recoveryRequired
            || store.recoveryInProgress
        )
        .accessibilityIdentifier("files.locations.refresh")
      }
    }
  }

  private var fileOperationSheets: some View {
    observedFiles
      .toolbar { filesToolbar }
      .refreshable {
        if store.selectedSpace == nil {
          await store.refreshSpaces()
        } else {
          await store.refreshFolder()
        }
      }
      .sheet(item: actionsSheetTarget, onDismiss: finishFileAction) { target in
        FileActionsSheet(itemName: target.item.name, cancel: { actions.dismiss(target.id) }) {
          itemActions(target.item, presentation: target)
        }
      }
      .sheet(item: $addAccount) { request in
        LoginView(
          initialServer: request.server, prefersAppPassword: request.prefersAppPassword,
          showsCancel: true, reauthorizing: request.reauthorizing)
      }
      .sheet(item: $detail) { ItemDetailsView(item: $0) }
      .sheet(item: $pendingRename) { target in
        RenameItemView(target: target) { search = "" }
      }
      .sheet(item: $uploadDestination) { UploadItemView(destination: $0) }
      .sheet(item: $scanDestination) { DocumentScanView(destination: $0) }
      .sheet(item: $draftDestination) {
        PrepareNewTextDraftView(destination: $0.folder, kind: $0.kind)
      }
      .sheet(item: $cloudNote) { LocalOCNoteView(cloudSelection: $0) }
      .sheet(item: $backupDestination) { FolderBackupSetupView(destination: $0) }
      .sheet(item: $photoBackupDestination) { destination in
        PhotoBackupReviewView(destination: destination, runs: store.folderBackupRuns)
      }
      .sheet(item: $incomingShareDestination) { IncomingSharesView(destination: $0) }
      .sheet(item: $relocation) { RelocateItemView(target: $0) }
      #if RAIUN_VAULT_LINKED
        .sheet(item: $vaultBrowser) { presentation in
          EncryptedSpaceBrowserView(model: store.encryptedSpaceBrowser, presentation: presentation)
        }
      #endif
  }

  private var accountAndItemSheets: some View {
    fileOperationSheets
      .sheet(item: $accountSearch) { context in
        SearchView(context: context) { search = "" }
      }
      .sheet(item: $accountFavorites) { context in
        FavoritesView(context: context) { search = "" }
      }
      .sheet(item: $accountRecents) { context in
        RecentsView(context: context) { search = "" }
      }
      .sheet(item: $accountNotifications, onDismiss: showSharesFromNotification) { context in
        NotificationsView(context: context) {
          guard scenePhase == .active, store.notificationsContextIsCurrent(context) else { return }
          notificationShares = context
          accountNotifications = nil
        }
      }
      .sheet(item: $projectSpaceCreation, onDismiss: refreshAfterProjectSpaceSheet) { access in
        ProjectSpaceCreationHost(access: access) { reason in
          switch reason {
          case .created, .reviewSpaces: projectSpacesToRefresh = access
          case .cancelled, .closed: break
          }
          projectSpaceCreation = nil
        }
      }
      .sheet(item: $accountReceivedShares) { context in
        ReceivedSharesView(context: context)
      }
      .sheet(item: $spaceMembers) { context in
        SpaceMembersView(context: context)
      }
      .sheet(item: $spaceTrash) { context in
        TrashView(context: context)
      }
      .sheet(item: $itemSharing) { context in
        ItemSharingView(context: context)
      }
      .sheet(
        item: $fileVersions,
        onDismiss: {
          if let selection = versionPreview.consume(store: store, active: scenePhase == .active) {
            store.previewVersion(selection) { versionPreview.current(selection.id) }
          }
        }
      ) { context in
        FileVersionsView(context: context) { selection in
          _ = try versionPreview.stage(selection, store: store, active: scenePhase == .active)
        }
      }
      .sheet(item: $itemActivity) { context in
        ItemActivitiesView(context: context)
      }
      .sheet(item: $textEditing) { context in
        TextFileEditorView(target: context)
      }
      .sheet(item: $documentApps) { context in
        ServerDocumentAppsView(target: context)
      }
      .sheet(item: $fileOpeningChoice, onDismiss: completeFileOpeningChoice) { request in
        NavigationStack {
          FileOpeningChoiceView(
            item: request.target.item,
            onPreview: { selectFileOpeningChoice(.preview, for: request.target) },
            onShareCopy: { selectFileOpeningChoice(.shareCopy, for: request.target) },
            onCancel: {
              pendingFileOpeningChoice = nil
              fileOpeningChoice = nil
            })
        }
      }
  }

  @ViewBuilder private var browserContent: some View {
    if usesInlineActions {
      ScrollViewReader { proxy in
        content
          .onChange(of: inlineActions.target?.id) { _, id in
            guard let target = inlineActions.target, target.id == id,
              target.isCurrent(in: store, active: scenePhase == .active)
            else { return }
            // One scroll for the user's disclosure, keeping the expanded panel in its root.
            proxy.scrollTo(Data(target.item.id.utf8), anchor: .top)
          }
      }
    } else {
      content
    }
  }

  private var allSpacesButton: some View {
    Button {
      guard scenePhase == .active else { return }
      search = ""
      searchFocused = false
      store.showSpaceLocations()
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "externaldrive.badge.icloud")
          .font(.system(size: 20)).accessibilityHidden(true)
        Text(verbatim: store.breadcrumbs.last?.name ?? store.selectedSpace?.name ?? "")
          .font(.headline)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Image(systemName: "chevron.down")
          .font(.system(size: 12)).accessibilityHidden(true)
      }
      .frame(minHeight: 44)
    }
    .disabled(store.recoveryRequired || store.recoveryInProgress)
    .accessibilityLabel("All spaces")
    .accessibilityValue(
      Text(verbatim: store.breadcrumbs.last?.name ?? store.selectedSpace?.name ?? "")
    )
    .accessibilityIdentifier("files.all-spaces")
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal)
  }

  @ViewBuilder private var folderBreadcrumb: some View {
    let names = store.breadcrumbs.map(\.name)
    if names.count > 1, let sceneID {
      let generation = store.contextGeneration
      FolderBreadcrumbView(names: names) { index in
        guard scenePhase == .active, store.contextGeneration == generation,
          let sceneRevision = store.appLock.ownerSceneRevision(sceneID)
        else { return }
        Task { @MainActor in
          guard scenePhase == .active else { return }
          await store.jumpToFolderAncestor(
            at: index, generation: generation, scene: sceneID, sceneRevision: sceneRevision
          ) {
            search = ""
            searchFocused = false
            inlineActions.clear()
          }
        }
      }
      .disabled(store.recoveryRequired || store.recoveryInProgress)
    }
  }

  private var currentToolbarScope: BrowserToolbarScope? {
    guard scenePhase == .active, store.contentIsReady, !store.loading,
      !store.recoveryRequired, !store.recoveryInProgress, let account = store.selectedAccount
    else { return nil }
    guard sceneID != nil || store.isUITest else { return nil }
    let sceneRevision = sceneID.flatMap { store.appLock.ownerSceneRevision($0) }
    if sceneID != nil && sceneRevision == nil { return nil }
    return BrowserToolbarScope(
      generation: store.contextGeneration, accessEpoch: store.appLock.presentationIdentity,
      scene: sceneID, sceneRevision: sceneRevision, account: Data(account.id.utf8),
      server: Data(account.server.absoluteString.utf8),
      space: store.selectedSpace.map { Data($0.id.utf8) },
      spaceRoot: store.selectedSpace.map { Data($0.davRoot.absoluteString.utf8) },
      spaceRootID: store.selectedSpace.map { Data($0.rootItemID.utf8) },
      folder: store.folder.map { Data($0.absoluteString.utf8) },
      folderID: store.breadcrumbs.last.map { Data($0.itemID.utf8) })
  }

  private var addActionsAvailable: Bool {
    store.selectedSpace != nil && (!store.isUITest || UploadPickerUITestMode.enabled)
      && !store.loading && !store.recoveryRequired && !store.recoveryInProgress
  }

  private var usesCompactAdd: Bool {
    openNavigationMenu != nil && store.selectedSpace != nil
  }

  private var compactAddButton: some View {
    let enabled = addActionsAvailable && currentToolbarScope != nil
    return Button("Add", systemImage: "plus") {
      toggleToolbar(.add)
    }
    .labelStyle(.iconOnly)
    .font(.system(size: 22, weight: .medium))
    .foregroundStyle(enabled ? theme.canvas : theme.mutedText)
    .frame(width: 56, height: 56)
    .background(
      enabled ? theme.accent : theme.surface,
      in: RoundedRectangle(cornerRadius: 16)
    )
    .contentShape(RoundedRectangle(cornerRadius: 16))
    .buttonStyle(.plain)
    .disabled(!enabled)
    .accessibilityAddTraits(toolbarPresentation?.kind == .add ? .isSelected : [])
    .accessibilityIdentifier("files.add")
    .frame(maxWidth: .infinity, alignment: .trailing)
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
  }

  private func toggleToolbar(_ kind: BrowserToolbarPresentation.Kind) {
    if toolbarPresentation?.kind == kind {
      toolbarPresentation = nil
      return
    }
    guard let scope = currentToolbarScope, kind != .add || addActionsAvailable else { return }
    searchFocused = false
    actions.dismiss()
    inlineActions.clear()
    toolbarPresentation = BrowserToolbarPresentation(kind: kind, scope: scope)
  }

  private func performToolbarAction(
    _ presentation: BrowserToolbarPresentation, action: () -> Void
  ) {
    guard toolbarPresentation == presentation, currentToolbarScope == presentation.scope,
      presentation.kind != .add || addActionsAvailable
    else { return }
    toolbarPresentation = nil
    actions.dismiss()
    inlineActions.clear()
    action()
  }

  private func toolbarPanel(_ presentation: BrowserToolbarPresentation) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 4) {
        Text(presentation.kind.title)
          .font(.headline).accessibilityAddTraits(.isHeader)
        if presentation.kind != .sort, let account = store.selectedAccount {
          Text(verbatim: account.displayName)
          Text(verbatim: account.server.host ?? "")
            .font(.caption).foregroundStyle(theme.mutedText)
        }
        switch presentation.kind {
        case .history: historyActions(presentation)
        case .add: addActions(presentation)
        case .sort:
          FolderSortOptions(sort: folderSort) { selection in
            performToolbarAction(presentation) { folderSort = selection }
          }
        }
        Button("Close") { toolbarPresentation = nil }
          .accessibilityIdentifier(presentation.kind.closeID)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding()
      .buttonStyle(BrowserToolbarButtonStyle())
    }
    .background { RaiunMenuBackground() }
    .accessibilityIdentifier(presentation.kind.panelID)
  }

  @ViewBuilder private func historyActions(_ scope: BrowserToolbarPresentation) -> some View {
    #if RAIUN_VAULT_LINKED
      if !store.isUITest {
        Button("Encrypted Spaces", systemImage: "lock") {
          performToolbarAction(scope) {
            guard scenePhase == .active else { return }
            vaultBrowser = store.encryptedSpaceBrowser.start(in: store)
          }
        }
        .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
        if let space = store.selectedSpace, let parent = store.breadcrumbs.last {
          Button("Encrypted Folders", systemImage: "lock") {
            performToolbarAction(scope) {
              guard scenePhase == .active else { return }
              let folder = EncryptedSpaceBrowser.FolderParent(
                space: space, url: parent.url, id: parent.itemID)
              vaultBrowser = store.encryptedSpaceBrowser.start(in: store, folderParent: folder)
            }
          }
          .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
          .accessibilityIdentifier("files.encrypted-folders")
        }
      }
    #endif
    if store.selectedSpace == nil && !store.isUITest {
      Button("Create Space", systemImage: "externaldrive.badge.plus") {
        performToolbarAction(scope) {
          guard scenePhase == .active else { return }
          projectSpaceCreation = store.projectSpaceCreationAccess(in: sceneID)
        }
      }
      .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
      .accessibilityIdentifier("files.create-space")
    }
    Button("Recents", systemImage: "clock") {
      performToolbarAction(scope) { accountRecents = store.recentContext() }
    }
    .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
    .accessibilityIdentifier("files.recents")
    if !store.isUITest {
      Button("Shared with me", systemImage: "person.2") {
        performToolbarAction(scope) {
          guard scenePhase == .active else { return }
          accountReceivedShares = store.searchContext()
        }
      }
      .disabled(store.searchContext() == nil)
      .accessibilityIdentifier("files.received-shares")
    }
    if let showSavedItems, !store.isUITest {
      Button("Saved Items", systemImage: "bookmark") {
        performToolbarAction(scope) { showSavedItems() }
      }
      .disabled(store.searchContext() == nil)
      .accessibilityIdentifier("files.saved-folders")
    }
    FavoritesToolbarButton(model: store.favorites) {
      performToolbarAction(scope) { accountFavorites = store.searchContext() }
    }
    if store.selectedSpace != nil {
      if store.selectedSpace?.isProject == true && !store.isUITest {
        Button("Space members", systemImage: "person.2") {
          performToolbarAction(scope) { spaceMembers = store.spaceMembersContext() }
        }
        .disabled(store.spaceMembersContext() == nil)
        .accessibilityIdentifier("files.space-members")
      }
      Button("Deleted files", systemImage: "trash") {
        performToolbarAction(scope) { spaceTrash = store.trashContext() }
      }
      .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
      .accessibilityIdentifier("files.deleted-files")
    }
  }

  @ViewBuilder private func addActions(_ presentation: BrowserToolbarPresentation) -> some View {
    Button("New folder", systemImage: "folder.badge.plus") {
      performToolbarAction(presentation) { newFolder = true }
    }
    .disabled(store.isUITest)
    Button("Upload file", systemImage: "arrow.up.doc") {
      performToolbarAction(presentation) {
        guard let account = store.selectedAccount, let space = store.selectedSpace else { return }
        uploadDestination = UploadDestination(
          account: account, space: space, folder: store.folder,
          folderItemID: store.breadcrumbs.last?.itemID, generation: store.contextGeneration)
      }
    }
    .accessibilityIdentifier("files.add.upload")
    if !store.isUITest {
      Button("New text draft", systemImage: "square.and.pencil") {
        performToolbarAction(presentation) { createDraft(.plainText) }
      }
      .disabled(scenePhase != .active || store.folderDestination() == nil)
      .accessibilityIdentifier("files.new-text-draft")
      Button("New Markdown draft", systemImage: "doc.text") {
        performToolbarAction(presentation) { createDraft(.markdown) }
      }
      .disabled(scenePhase != .active || store.folderDestination() == nil)
      .accessibilityIdentifier("files.new-markdown-draft")
      Button("New OpenCloud note draft", systemImage: "note.text") {
        performToolbarAction(presentation) { createDraft(.openCloudNote) }
      }
      .disabled(scenePhase != .active || store.folderDestination() == nil)
      .accessibilityIdentifier("files.new-note-draft")
      Button("Scan document", systemImage: "doc.viewfinder") {
        performToolbarAction(presentation) { scanDestination = store.folderDestination() }
      }
      Button("Set up folder backup", systemImage: "externaldrive.badge.plus") {
        performToolbarAction(presentation) { backupDestination = store.folderDestination() }
      }
      Button("Review camera backup", systemImage: "photo.on.rectangle") {
        performToolbarAction(presentation) {
          guard scenePhase == .active else { return }
          photoBackupDestination = store.folderDestination()
        }
      }
      .disabled(store.folderDestination() == nil)
      if IncomingShareInbox.existingDirectory() != nil {
        Button("Shared with Raiun", systemImage: "tray.and.arrow.up") {
          performToolbarAction(presentation) {
            incomingShareDestination = store.folderDestination()
          }
        }
      }
    }
  }

  @ViewBuilder private var folderFilterControls: some View {
    if let scope = currentFilterScope {
      let generation = store.contextGeneration
      FolderQuickFilterControls(
        filter: Binding(
          get: { activeFolderFilter },
          set: { selection in
            guard currentFilterScope == scope, store.contextGeneration == generation,
              folderQuery.isEmpty, scenePhase == .active, !store.loading,
              !store.recoveryRequired, !store.recoveryInProgress,
              selection != activeFolderFilter
            else { return }
            folderFilter = ScopedFolderQuickFilter(scope: scope, selection: selection)
            actions.dismiss()
            inlineActions.clear()
          }),
        showFilters: folderQuery.isEmpty
      )
      .id(scope)
      .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
    }
  }

  private var browseToolbar: some View {
    BrowserBrowseToolbar(
      hasFolder: store.selectedSpace != nil,
      showsAdd: store.selectedSpace != nil && !usesCompactAdd, layout: fileLayout,
      historySelected: toolbarPresentation?.kind == .history,
      addSelected: toolbarPresentation?.kind == .add,
      historyEnabled: currentToolbarScope != nil,
      addEnabled: addActionsAvailable && currentToolbarScope != nil,
      openHistory: { toggleToolbar(.history) }, openAdd: { toggleToolbar(.add) },
      toggleLayout: {
        guard currentToolbarScope != nil else { return }
        searchFocused = false
        toolbarPresentation = nil
        actions.dismiss()
        inlineActions.clear()
        fileDisplayPreferences.layout = fileLayout.next
      },
      sortControl: { folderSortButton })
  }

  @ViewBuilder private var folderSortButton: some View {
    if currentFilterScope != nil {
      Button {
        toggleToolbar(.sort)
      } label: {
        Label(
          folderSort.criterion.title,
          systemImage: folderSort.ascending ? "arrow.up" : "arrow.down"
        )
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: 44)
      }
      .accessibilityLabel("Sort")
      .accessibilityValue(
        Text(folderSort.criterion.title) + Text(verbatim: " ")
          + Text(folderSort.ascending ? "Ascending" : "Descending")
      )
      .accessibilityIdentifier("files.folder-sort")
      .accessibilityAddTraits(toolbarPresentation?.kind == .sort ? .isSelected : [])
      .disabled(currentToolbarScope == nil)
    }
  }

  private var topSearchBar: some View {
    BrowserTopSearchBar(
      searchExpanded: $searchExpanded, query: $search, searchFocused: $searchFocused,
      hasFolder: store.selectedSpace != nil,
      accountActionsEnabled: scenePhase == .active && store.contentIsReady
        && !store.loading && !store.recoveryRequired && !store.recoveryInProgress,
      openMenu: openNavigationMenu == nil ? nil : openBrowseDrawer,
      openAccountSearch: openAccountSearch,
      openNotifications: {
        guard scenePhase == .active, currentToolbarScope != nil else { return }
        searchFocused = false
        toolbarPresentation = nil
        accountNotifications = store.notificationsContext()
      },
      accountMenu: { accountMenu }
    )
    .background {
      RaiunChromeBackground(finish: RaiunSurfaceFinish(rawValue: topBarFinish) ?? .opaque)
    }
  }

  private func openBrowseDrawer() {
    guard let openNavigationMenu else { return }
    searchFocused = false
    toolbarPresentation = nil
    openNavigationMenu()
  }

  private func openAccountSearch() {
    guard scenePhase == .active else { return }
    searchFocused = false
    toolbarPresentation = nil
    accountSearch = store.searchContext()
  }

  @ViewBuilder private var emptyLocations: some View {
    if store.selectedAccount == nil {
      ContentUnavailableView("Select an account", systemImage: "person.crop.circle")
    } else {
      ContentUnavailableView {
        switch store.spaceDiscovery {
        case .notChecked:
          Label("Check for Spaces", systemImage: "externaldrive")
        case .loaded:
          Label("No Spaces available", systemImage: "externaldrive")
        case .failed:
          Label("Couldn't load Spaces", systemImage: "exclamationmark.circle")
        }
      } description: {
        if case .failed(let failure, _) = store.spaceDiscovery {
          Text(failure)
        }
      } actions: {
        if case .failed(_, needsSignIn: true) = store.spaceDiscovery,
          let account = store.selectedAccount
        {
          let canReauthorize = account.oauth?.verifiedServerUserID != nil
          Button(canReauthorize ? LocalizedStringKey("Sign in again") : "Add account") {
            guard scenePhase == .active, store.selectedAccount == account else { return }
            addAccount = AddAccountRequest(
              server: account.server, prefersAppPassword: account.oauth == nil,
              reauthorizing: canReauthorize ? account : nil)
          }
          .buttonStyle(.bordered)
          .accessibilityIdentifier(
            canReauthorize ? "files.locations.sign-in-again" : "files.locations.add-account")
        }
      }
    }
  }

  @ViewBuilder private var content: some View {
    if store.selectedSpace == nil {
      List {
        if let account = store.selectedAccount {
          Section {
            Label {
              VStack(alignment: .leading) {
                Text(account.displayName).fontWeight(.semibold)
                Text(account.server.host ?? "").font(.caption).foregroundStyle(theme.mutedText)
              }
            } icon: {
              Image(systemName: "person.crop.circle")
                .foregroundStyle(selectedAccountAccent)
            }
          }
        }
        Section("Locations") {
          if store.spaces.isEmpty && !store.loading {
            emptyLocations
              .listRowBackground(Color.clear)
              .listRowSeparator(.hidden)
          }
          ForEach(store.spaces) { space in
            Button {
              Task { await store.selectSpace(space) }
            } label: {
              SpaceLocationLabel(space: space)
            }
            .accessibilityIdentifier("files.location.\(space.id)")
          }
        }
      }
    } else if fileLayout == .tiles {
      ScrollView {
        folderFilterControls
        if visibleItems.isEmpty && !store.loading {
          ContentUnavailableView(emptyFolderTitle, systemImage: "folder")
        }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 16) {
          ForEach(visibleItems) { item in
            if usesInlineActions {
              VStack(alignment: .leading, spacing: 4) {
                gridButton(item)
                inlineActionsRow(item)
              }
              .id(Data(item.id.utf8))
            } else {
              VStack(spacing: 0) {
                gridButton(item)
                  .contextMenu { itemActions(item) }
                itemActionsButton(item)
              }
            }
          }
        }.padding()
      }
      .background { RaiunWallpaperCanvas() }
      .accessibilityIdentifier("files.grid")
    } else {
      List {
        folderFilterControls
          .listRowInsets(EdgeInsets())
          .listRowBackground(Color.clear)
          .listRowSeparator(.hidden)
        if visibleItems.isEmpty && !store.loading {
          ContentUnavailableView(emptyFolderTitle, systemImage: "folder")
            .listRowSeparator(.hidden)
        }
        ForEach(visibleItems) { item in
          if usesInlineActions {
            inlineActionsRow(item, compact: true)
              .id(Data(item.id.utf8))
              .listRowInsets(
                EdgeInsets(
                  top: fileLayout == .condensed ? 2 : 10, leading: 16,
                  bottom: fileLayout == .condensed ? 2 : 10, trailing: 16)
              )
              .listRowSeparator(showFileRowDividers ? .visible : .hidden)
              .listRowBackground(theme.surface)
              .listRowSeparatorTint(theme.divider)
          } else {
            HStack(spacing: 8) {
              Button {
                activate(item)
              } label: {
                FileRow(
                  item: item, thumbnails: store.isUITest ? nil : thumbnails,
                  display: fileDisplay, condensed: fileLayout == .condensed
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .accessibilityIdentifier("files.item.\(item.id)")
              itemActionsButton(item)
            }
            .contextMenu { itemActions(item) }
            .listRowSeparator(showFileRowDividers ? .visible : .hidden)
            .listRowBackground(theme.surface)
            .listRowSeparatorTint(theme.divider)
          }
        }
      }
      .listStyle(.plain)
      .scrollContentBackground(.hidden)
      .background { RaiunWallpaperCanvas() }
      .accessibilityIdentifier("files.list")
    }
  }

  private func gridButton(_ item: CloudItem) -> some View {
    Button {
      activate(item)
    } label: {
      VStack(alignment: .leading, spacing: 10) {
        Text(verbatim: fileDisplay.name(for: item))
          .font(.callout).foregroundStyle(.primary).lineLimit(3)
          .accessibilityLabel(Text(verbatim: item.name))
        gridGlyph(item)
          .frame(maxWidth: .infinity)
          .accessibilityHidden(true)
        BrowserFileMetadata(item: item, display: fileDisplay)
      }
      .padding(12)
      .frame(maxWidth: .infinity, minHeight: 140, alignment: .topLeading)
      .background(theme.surface, in: RoundedRectangle(cornerRadius: 14))
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier("files.item.\(item.id)")
  }

  @ViewBuilder private func gridGlyph(_ item: CloudItem) -> some View {
    let fallback = Image(systemName: item.isFolder ? "folder.fill" : "doc.fill")
      .font(.system(size: 40))
      .foregroundStyle(item.isFolder ? theme.folder : theme.fileIcon)
    if !store.isUITest && FileThumbnailClient.supports(item) {
      BrowserMediaThumbnail(item: item, thumbnails: thumbnails, width: 40, height: 40) { fallback }
    } else {
      fallback
    }
  }

  private func inlineActionsRow(_ item: CloudItem, compact: Bool = false) -> some View {
    let target = inlineActions.target
    let expanded =
      target?.matches(item) == true
      && target?.isCurrent(in: store, active: scenePhase == .active) == true
    return VStack(alignment: .leading, spacing: 4) {
      if compact {
        HStack(spacing: 8) {
          Button {
            activate(item)
          } label: {
            FileRow(
              item: item, thumbnails: store.isUITest ? nil : thumbnails,
              display: fileDisplay, condensed: fileLayout == .condensed
            )
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityIdentifier("files.item.\(item.id)")
          inlineActionsDisclosure(item, target: target, expanded: expanded, compact: true)
            .layoutPriority(1)
        }
      } else {
        inlineActionsDisclosure(item, target: target, expanded: expanded, compact: false)
      }
      if expanded, let target {
        VStack(alignment: .leading, spacing: 4) {
          itemActions(target.item, target: target)
          Button {
            inlineActions.dismiss(target.id)
          } label: {
            Text("Close actions").fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          }
        }
        .padding(8)
        .background(
          Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12)
        )
        .accessibilityIdentifier("files.actions-panel.\(item.id)")
        .onDisappear { inlineActions.dismiss(target.id) }
      }
    }
    .buttonStyle(.borderless)
  }

  private func inlineActionsDisclosure(
    _ item: CloudItem, target: AppLockFileActionTarget?, expanded: Bool, compact: Bool
  ) -> some View {
    Button {
      if expanded, let target {
        inlineActions.dismiss(target.id)
      } else {
        inlineActions.open(item, in: store, active: scenePhase == .active)
      }
    } label: {
      if compact {
        Label("Actions", systemImage: expanded ? "chevron.up" : "ellipsis.circle")
          .labelStyle(.iconOnly)
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(Rectangle())
      } else {
        Label("Actions", systemImage: expanded ? "chevron.up" : "chevron.down")
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .contentShape(Rectangle())
      }
    }
    .accessibilityLabel("Actions for \(item.name)")
    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    .accessibilityIdentifier("files.actions.\(item.id)")
    .disabled(
      store.loading || !store.contentIsReady || store.recoveryRequired || store.recoveryInProgress
    )
  }

  private func itemActionsButton(_ item: CloudItem) -> some View {
    Button {
      guard !usesInlineActions else { return }
      actions.open(item, in: store, active: scenePhase == .active)
    } label: {
      Label("Actions", systemImage: "ellipsis.circle")
        .labelStyle(.iconOnly)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .accessibilityLabel(Text("Actions for \(item.name)"))
    .accessibilityIdentifier("files.actions.\(item.id)")
  }

  private var actionsSheetTarget: Binding<FileActionsTarget?> {
    let presentedID = actions.target?.id
    return Binding(
      get: { usesInlineActions ? nil : actions.target },
      set: { target in
        if target == nil, let presentedID { actions.dismiss(presentedID) }
      })
  }

  private func finishFileAction() {
    // Destination sheets and alerts can be presented after the Actions sheet has closed.
    let action = actions.takeSelection(
      in: store, active: scenePhase == .active && !usesInlineActions)
    action?()
  }

  @ViewBuilder private func itemActions(
    _ item: CloudItem, presentation: FileActionsTarget? = nil,
    target: AppLockFileActionTarget? = nil
  ) -> some View {
    let fullWidth = target != nil || presentation != nil
    let current: @MainActor () -> Bool = {
      if let target { return target.isCurrent(in: store, active: scenePhase == .active) }
      guard let presentation else { return true }
      return scenePhase == .active && !usesInlineActions && presentation.isCurrent(in: store)
    }
    let dispatch: FileActionDispatch = { action in
      if let target {
        guard inlineActions.consume(target.id, in: store, active: scenePhase == .active) else {
          return
        }
      } else if let presentation {
        guard !usesInlineActions else { return }
        actions.select(presentation.id, in: store, active: scenePhase == .active, action: action)
        return
      }
      action()
    }
    FileActionButton(
      title: "Sharing", systemImage: "person.2", inline: fullWidth,
      dispatch: dispatch
    ) {
      itemSharing = store.sharingContext(for: item)
    }
    .disabled(
      store.loading || store.recoveryRequired || store.recoveryInProgress
        || item.isEncryptedBoundary)
    if !item.isFolder {
      FileActionButton(
        title: "Preview", systemImage: "eye", inline: fullWidth,
        dispatch: dispatch
      ) { preview(item) }
      .disabled(
        store.loading || store.recoveryRequired || store.recoveryInProgress
          || item.isEncryptedBoundary
      )
      .accessibilityIdentifier("files.preview")
    }
    if store.ordinaryFileCopyAvailable,
      (try? OrdinaryFileCopyReader.validateSource(item)) != nil
    {
      FileActionButton(
        title: "Share a copy", systemImage: "square.and.arrow.up", inline: fullWidth,
        dispatch: dispatch
      ) {
        guard scenePhase == .active, current(),
          let access = try? store.fileCopyAccess(for: item, in: sceneID)
        else { return }
        fileCopyShare.start(access, in: store)
      }
      .disabled(fileCopyShare.preparing)
      .accessibilityIdentifier("files.share-copy")
    }
    if !store.isUITest && FileVersionsContext.ordinaryVersion(item) {
      FileActionButton(
        title: "Open in web app", systemImage: "safari", inline: fullWidth,
        dispatch: dispatch
      ) {
        if scenePhase == .active { documentApps = store.serverDocumentAppsTarget(for: item) }
      }
      .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
      .accessibilityIdentifier("files.server-document-apps")
    }
    if !store.isUITest, (try? TextEditorDocument.validateEligibility(for: item)) != nil {
      FileActionButton(
        title: "Edit text", systemImage: "square.and.pencil", inline: fullWidth,
        dispatch: dispatch
      ) {
        guard let session = store.searchContext(), let space = store.selectedSpace else { return }
        let target = FileActionsTarget(
          session: session, space: space, folder: store.folder, item: item)
        if scenePhase == .active && target.isCurrent(in: store) { textEditing = target }
      }
      .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
      .accessibilityIdentifier("files.edit-text")
    }
    if showSavedItems != nil && !store.isUITest && !item.isEncryptedBoundary {
      FileActionButton(
        title: item.isFolder ? "Save folder" : "Save file shortcut",
        systemImage: item.isFolder ? "folder.badge.plus" : "bookmark",
        inline: fullWidth, dispatch: dispatch
      ) {
        guard scenePhase == .active, current() else { return }
        do {
          _ = try store.saveShortcut(item)
          store.message = String(localized: "Saved shortcut updated.")
        } catch FolderShortcutError.limitReached {
          store.message = String(localized: "Remove a saved item before adding another.")
        } catch {
          store.message = String(localized: "Could not save this shortcut.")
        }
      }
      .disabled(store.searchContext() == nil)
      .accessibilityIdentifier(item.isFolder ? "files.set-saved-folder" : "files.set-saved-file")
    }
    FavoritesFileActions(
      item: item, model: store.favorites, inline: fullWidth,
      dispatch: dispatch, isCurrent: current)
    if FileVersionsContext.ordinaryVersion(item) {
      FileActionButton(
        title: "Version history", systemImage: "clock.arrow.circlepath",
        inline: fullWidth, identifier: "files.version-history",
        dispatch: dispatch
      ) {
        fileVersions = store.fileVersionsContext(for: item)
      }
      .disabled(store.fileVersionsContext(for: item) == nil)
    }
    if !store.isUITest && !item.isEncryptedBoundary {
      FileActionButton(
        title: "Activity", systemImage: "clock", inline: fullWidth, dispatch: dispatch
      ) {
        guard let session = store.searchContext(), let space = store.selectedSpace else { return }
        let target = FileActionsTarget(
          session: session, space: space, folder: store.folder, item: item)
        if scenePhase == .active && target.isCurrent(in: store) { itemActivity = target }
      }
      .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
      .accessibilityIdentifier("files.activity")
    }
    FileActionButton(
      title: "Details", systemImage: "info.circle", inline: fullWidth,
      dispatch: dispatch
    ) {
      detail = item
    }
    FileActionButton(
      title: "Rename", systemImage: "pencil", inline: fullWidth,
      dispatch: dispatch
    ) {
      guard let account = store.selectedAccount, let space = store.selectedSpace else { return }
      pendingRename = RenameTarget(
        item: item, account: account, space: space, folder: store.folder)
    }
    .disabled(store.loading || store.recoveryRequired || item.isEncryptedBoundary)
    FileActionButton(
      title: "Copy", systemImage: "doc.on.doc", inline: fullWidth,
      dispatch: dispatch
    ) {
      relocation = store.relocationTarget(item: item, operation: .copy)
    }
    .disabled(store.loading || store.recoveryRequired || item.isEncryptedBoundary)
    FileActionButton(
      title: "Move", systemImage: "folder", inline: fullWidth,
      dispatch: dispatch
    ) {
      relocation = store.relocationTarget(item: item, operation: .move)
    }
    .disabled(store.loading || store.recoveryRequired || item.isEncryptedBoundary)
    if !store.isUITest {
      if !item.isFolder {
        FileActionButton(
          title: "Save offline", systemImage: "arrow.down.circle", inline: fullWidth,
          dispatch: dispatch
        ) {
          Task {
            guard current() else { return }
            await store.download(item, scene: sceneID)
          }
        }
      }
      FileActionButton(
        title: "Delete", systemImage: "trash", role: .destructive, inline: fullWidth,
        dispatch: dispatch
      ) {
        pendingDelete = item
      }
    }
  }

  private var accountMenu: some View {
    Menu {
      ForEach(store.accounts) { account in
        Button(account.displayName) { Task { await store.selectAccount(account) } }
      }
      Button("Add account", systemImage: "person.badge.plus") { addAccount = AddAccountRequest() }
    } label: {
      Image(systemName: "person.crop.circle")
        .foregroundStyle(selectedAccountAccent)
        .accessibilityLabel("Accounts")
    }
  }

  private var selectedAccountAccent: Color {
    guard let account = store.selectedAccount else { return theme.accent }
    return (store.accountAccents[account.id] ?? .automatic(for: account.id)).indicator
  }

  private func activate(_ item: CloudItem) {
    if item.isFolder {
      search = ""
      Task { await store.openFolder(item) }
    } else if shouldAskBeforeSharing(item) {
      askBeforeSharing(item)
    } else {
      preview(item)
    }
  }

  private func shouldAskBeforeSharing(_ item: CloudItem) -> Bool {
    guard !item.isEncryptedBoundary, let kind = FileOpeningKind.classify(filename: item.name) else {
      return false
    }
    return switch kind {
    case .text: askBeforeSharingText
    case .pdf: askBeforeSharingPDF
    case .image: askBeforeSharingImages
    }
  }

  private func askBeforeSharing(_ item: CloudItem) {
    guard fileOpeningChoice == nil, pendingFileOpeningChoice == nil, scenePhase == .active,
      let session = store.searchContext(),
      let space = store.selectedSpace
    else { return }
    let target = FileActionsTarget(session: session, space: space, folder: store.folder, item: item)
    guard target.isCurrent(in: store) else { return }
    guard store.ordinaryFileCopyAvailable,
      (try? OrdinaryFileCopyReader.validateSource(item)) != nil
    else {
      preview(item)
      return
    }
    fileOpeningChoice = FileOpeningChoiceTarget(target: target)
  }

  private func selectFileOpeningChoice(
    _ choice: PendingFileOpeningChoice.Choice, for target: FileActionsTarget
  ) {
    guard fileOpeningChoice?.id == target.id, pendingFileOpeningChoice == nil,
      scenePhase == .active, target.isCurrent(in: store)
    else { return }
    pendingFileOpeningChoice = PendingFileOpeningChoice(target: target, choice: choice)
    fileOpeningChoice = nil
  }

  private func completeFileOpeningChoice() {
    guard let pending = pendingFileOpeningChoice else { return }
    pendingFileOpeningChoice = nil
    guard scenePhase == .active, pending.target.isCurrent(in: store) else { return }
    switch pending.choice {
    case .preview:
      preview(pending.target.item)
    case .shareCopy:
      guard store.ordinaryFileCopyAvailable,
        let access = try? store.fileCopyAccess(for: pending.target.item, in: sceneID),
        fileCopyShare.start(access, in: store)
      else {
        store.message = String(localized: "Could not prepare a copy to share.")
        return
      }
    }
  }

  private struct DraftDestination: Identifiable {
    let id = UUID()
    let folder: OrdinaryFolderDestination
    let kind: NewTextDraftKind
  }

  private func createDraft(_ kind: NewTextDraftKind) {
    guard scenePhase == .active, let folder = store.folderDestination() else { return }
    draftDestination = DraftDestination(folder: folder, kind: kind)
  }

  private func preview(_ item: CloudItem) {
    guard CloudOCNoteSelection.usesNoteViewer(item) else {
      store.preview(item)
      return
    }
    guard scenePhase == .active, cloudNote == nil else { return }
    do {
      cloudNote = try store.captureCloudOCNote(item, ownerScene: sceneID)
    } catch is CancellationError {
    } catch {
      store.message = String(localized: "This note could not be displayed.")
    }
  }
}

private struct RenameTarget: Identifiable {
  let id = UUID()
  let item: CloudItem
  let account: SavedAccount
  let space: CloudSpace
  let folder: URL?
}

private struct RenameItemView: View {
  let target: RenameTarget
  let onRenamed: () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @State private var name: String
  @State private var errorMessage: String?
  @State private var saving = false
  @State private var operation: Task<Void, Never>?
  @FocusState private var nameFocused: Bool

  init(target: RenameTarget, onRenamed: @escaping () -> Void) {
    self.target = target
    self.onRenamed = onRenamed
    _name = State(initialValue: target.item.name)
  }

  private var contextAvailable: Bool {
    !store.recoveryRequired && !store.recoveryInProgress && store.selectedAccount == target.account
      && store.selectedSpace == target.space && store.folder == target.folder
      && store.items.contains(target.item)
  }

  private var validationMessage: String? {
    guard contextAvailable else { return "This folder changed. Cancel and reopen Rename." }
    do {
      _ = try store.makeClient(target.account).childURL(
        name: name, parent: target.item.url.deletingLastPathComponent(), in: target.space)
      return nil
    } catch let error as CloudError { return error.localizedDescription } catch {
      return "Enter a valid file or folder name."
    }
  }

  private var canSubmit: Bool {
    !saving && !store.loading && !store.isUITest && validationMessage == nil
      && !name.utf8.elementsEqual(target.item.name.utf8)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section("Item") {
          Text(target.item.name)
          LabeledContent("Account", value: target.account.displayName)
          LabeledContent(
            "Server", value: target.account.server.host ?? target.account.server.absoluteString)
          LabeledContent("Space", value: target.space.name)
        }
        Section {
          TextField("New name", text: $name)
            .accessibilityIdentifier("rename.name")
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .focused($nameFocused).submitLabel(.done)
            .disabled(saving || store.loading)
            .onSubmit { if canSubmit { submit() } }
        } header: {
          Text("New name")
        } footer: {
          Text("Choose a new name in the same folder.")
        }
        if let message = errorMessage ?? validationMessage {
          Section {
            Label(message, systemImage: "exclamationmark.triangle")
              .accessibilityIdentifier("rename.error")
          }
        }
        if saving {
          Section { ProgressView("Renaming…") }
        }
      }
      .navigationTitle("Rename")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) {
            operation?.cancel()
            dismiss()
          }
          .accessibilityIdentifier("rename.cancel")
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Rename") { submit() }
            .accessibilityIdentifier("rename.submit")
            .disabled(!canSubmit)
        }
      }
      .interactiveDismissDisabled(saving)
      .task { nameFocused = true }
      .onChange(of: name) { _, _ in errorMessage = nil }
      .onDisappear { operation?.cancel() }
    }
  }

  private func submit() {
    guard canSubmit, contextAvailable else { return }
    saving = true
    errorMessage = nil
    let requestedName = name
    operation = Task {
      do {
        guard contextAvailable else { throw CancellationError() }
        try await store.rename(target.item, name: requestedName)
        try Task.checkCancellation()
        onRenamed()
        dismiss()
      } catch is CancellationError {
        if !Task.isCancelled { errorMessage = "This folder changed. Cancel and reopen Rename." }
      } catch { errorMessage = error.localizedDescription }
      saving = false
    }
  }
}

struct FileRow: View {
  @Environment(\.raiunTheme) private var theme
  let item: CloudItem
  var thumbnails: BrowserThumbnails? = nil
  var display: BrowserFileDisplay? = nil
  var condensed = false
  var body: some View {
    HStack(spacing: condensed ? 10 : 14) {
      if let thumbnails, FileThumbnailClient.supports(item) {
        BrowserMediaThumbnail(
          item: item, thumbnails: thumbnails, width: condensed ? 24 : 34,
          height: condensed ? 21 : 26
        ) { glyph }
      } else {
        glyph
      }
      VStack(alignment: .leading, spacing: condensed ? 2 : 4) {
        Text(verbatim: display?.name(for: item) ?? item.name)
          .font(.body).foregroundStyle(.primary)
          .accessibilityLabel(Text(verbatim: item.name))
        BrowserFileMetadata(item: item, display: display)
      }
      Spacer(minLength: 4)
      if item.isFolder {
        Image(systemName: "chevron.right").font(.caption).foregroundStyle(theme.mutedText)
          .accessibilityHidden(true)
      }
    }
    .padding(.vertical, condensed ? 2 : 6)
    .frame(minHeight: condensed ? 44 : nil)
  }
  private var glyph: some View {
    Image(systemName: item.isFolder ? "folder.fill" : symbol)
      .font(.system(size: condensed ? 20 : 26))
      .foregroundStyle(item.isFolder ? theme.folder : theme.fileIcon)
      .frame(width: condensed ? 24 : 34).accessibilityHidden(true)
  }
  private var symbol: String {
    switch (item.name as NSString).pathExtension.lowercased() {
    case "pdf": "doc.richtext"
    case "jpg", "jpeg", "png", "heic": "photo"
    case "mp4", "mov": "film"
    default: "doc.text"
    }
  }
}

private struct BrowserFileMetadata: View {
  @Environment(\.raiunTheme) private var theme
  let item: CloudItem
  let display: BrowserFileDisplay?

  var body: some View {
    Group {
      if let kind, let modified {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 4) {
            kind
            Text(verbatim: "·").accessibilityHidden(true)
            modified
          }
          .fixedSize()
          VStack(alignment: .leading, spacing: 2) {
            kind
            modified
          }
        }
      } else {
        kind
        modified
      }
    }
    .font(.caption)
    .foregroundStyle(theme.mutedText)
  }

  private var kind: Text? {
    if item.isFolder { return Text("Folder") }
    guard let size = item.size else { return Text("File") }
    guard display?.showSize != false else { return nil }
    return Text(verbatim: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
  }

  private var modified: Text? {
    guard display?.showModified == true, let date = item.modifiedAt,
      date.timeIntervalSince1970 > 0
    else { return nil }
    let format: Date.FormatStyle =
      (0..<86_400).contains(Date.now.timeIntervalSince(date))
      ? .dateTime.hour().minute() : .dateTime.year().month().day()
    return Text(date, format: format)
  }
}

struct ItemDetailsView: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.raiunSceneID) private var sceneID
  let item: CloudItem
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var store: AppStore
  var body: some View {
    NavigationStack {
      Form {
        Section { FileRow(item: item) }
        if !item.isFolder {
          Section {
            Button("Save offline", systemImage: "arrow.down.circle") {
              Task { await store.download(item, scene: sceneID) }
              dismiss()
            }.disabled(store.isUITest)
          }
        }
        Section {
          detail("Name", value: item.name)
          if let size = item.size {
            detail("Size", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
          }
          if let modified = item.modifiedAt {
            detail("Modified", value: modified.formatted(date: .abbreviated, time: .shortened))
          }
        }
      }.navigationTitle("Details")
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
  }

  private func detail(_ label: LocalizedStringKey, value: String) -> some View {
    LabeledContent(label) {
      Text(verbatim: value)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}
