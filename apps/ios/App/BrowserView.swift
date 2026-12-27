import RaiunCore
import SwiftUI

struct BrowserView: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.raiunCompactDrawerIsOpen) private var drawerOpen
  @Environment(\.raiunWallpaper) private var wallpaper
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorScheme) private var colorScheme
  #if DEBUG
    @Environment(\.raiunDockRowBoundary) private var dockRowBoundary
  #endif
  @AppStorage(RaiunChromeSurface.topBar.storageKey)
  private var topBarFinish = RaiunSurfaceFinish.opaque.rawValue
  private let showSavedItems: (@MainActor () -> Void)?
  private let openNavigationMenu: (@MainActor () -> Void)?
  private let openAccounts: (@MainActor () -> Void)?
  private let openDeletedFiles: (@MainActor () -> Void)?
  private let onChooseLocation: @MainActor () -> Void
  private let isSpacesTab: Bool
  private let clearQueryRequest: UUID?
  private let fileChecksRequest: UUID?
  private let nativeFolderRequest: NativeFolderRequest?
  private let folderAddRequest: FolderAddRequest?
  private let consumeFolderAddRequest: (@MainActor (UUID) -> Void)?
  private let sharedFolderSort: Binding<BrowserFolderSort>?
  private let recentOpenRequest: RecentFileOpenRequest?
  private let acceptRecentOpen: (@MainActor (RecentFileOpenRequest) -> Void)?
  private let consumeRecentOpenRequest: (@MainActor (UUID) -> Bool)?

  @EnvironmentObject private var store: AppStore
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.dynamicTypeSize) private var selectionTextSize
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var search = ""
  @State private var searchExpanded = false
  @State private var filesVisible = false
  @State private var toolbarPresentation: BrowserToolbarPresentation?
  @State private var fileCheck: BrowserToolbarScope?
  @State private var checksPreferCloud = false
  @State private var checksStartWithSearch = false
  @State private var openLinkScope: BrowserToolbarScope?
  @State private var folderFilter: ScopedFolderQuickFilter?
  @State private var localFolderSort = BrowserFolderSort()
  @State private var selectionScope: BrowserToolbarScope?
  @State private var selectedFiles: [FileActionsTarget] = []
  @State private var bulkMutation: BulkFileMutationReview?
  @State private var bulkFilesCopy: BulkFilesCopyReview?
  @State private var fileBatch: BrowserFileBatch?
  @State private var batchRunning = false
  @State private var favoriteBatch: BrowserFavoriteBatch?
  @State private var pendingLocalRemoval: BrowserLocalRemoval?
  @State private var localRemovalResult: OfflineDownloadRemovalResult?
  @State private var newFolder = false
  @State private var folderName = ""
  @State private var pendingDelete: CloudItem?
  @State private var pendingRename: RenameTarget?
  @State private var uploadDestination: UploadDestination?
  @State private var fullScreenUploadDestination: UploadDestination?
  @State private var folderOfflineDownload: FolderOfflineDownloadAccess?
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
  @State private var inlineAccountSearch: AccountSearchContext?
  @State private var referenceRoute: ReferenceRoute?
  @State private var accountNotifications: AccountSearchContext?
  @State private var notificationShares: AccountSearchContext?
  @State private var projectSpaceCreation: ProjectSpaceCreationAccess?
  @State private var projectSpacesToRefresh: ProjectSpaceCreationAccess?
  @State private var projectSpaceEdit: ProjectSpaceEditAccess?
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
  @State private var markdownReadingID: UUID?
  @State private var cloudNote: CloudOCNoteSelection?
  @State private var draftHandoff: DraftHandoffSelection?
  @State private var documentApps: FileActionsTarget?
  @State private var nativePreview: FileActionsTarget?
  @State private var permanentLink: PermanentLinkCopy?
  @State private var fileOpeningChoice: FileOpeningChoiceTarget?
  @State private var pendingFileOpeningChoice: PendingFileOpeningChoice?
  @AppStorage(FileOpeningPreferenceKey.text) private var askBeforeSharingText = false
  @AppStorage(FileOpeningPreferenceKey.pdf) private var askBeforeSharingPDF = false
  @AppStorage(FileOpeningPreferenceKey.image) private var askBeforeSharingImages = false
  private var fileDisplayPreferences = BrowserFileDisplayPreferences()
  private let folderPreferences = BrowserFolderPreferences.shared
  @AppStorage(FileListAppearance.dividersKey)
  private var showFileRowDividers = FileListAppearance.dividersDefault
  @State private var addAccount: AddAccountRequest?
  @State private var accountInformation: AccountSearchContext?
  @State private var actions = FileActionsPresentation()
  @State private var inlineActions = AppLockFileActions()
  @FocusState private var searchFocused: Bool

  private struct AddAccountRequest: Identifiable {
    let id = UUID()
    var server: URL? = nil
    var prefersAppPassword = false
    var reauthorizing: SavedAccount? = nil
  }

  private enum ReferenceRoute {
    case favorites(AccountSearchContext)
    case recents(AccountSearchContext)
    case details(ItemDetailsRequest)
  }

  fileprivate struct ItemDetailsRequest {
    let item: CloudItem
    let location: String
    let fileType: String
    let savedPhoto: SavedPhotoDetailsAccess?

  }

  private struct BrowserFileBatch {
    let id: UUID
    let scope: BrowserToolbarScope
  }

  private struct BrowserLocalRemoval {
    let toolbar: BrowserToolbarScope
    let targets: [FileActionsTarget]
    let records: Set<OfflineRecord>
    let accountID: String
    let spaceID: String
    let scene: AppLockSceneState.ID
    let sceneRevision: UUID
    let admission: AppLockController.Admission
  }

  private struct BrowserFavoriteBatch {
    let id: UUID
    let scope: BrowserToolbarScope
    var task: Task<Void, Never>?
    var result: OrdinaryFileFavoriteBatchResult?
  }

  init(
    showSavedItems: (@MainActor () -> Void)? = nil,
    openNavigationMenu: (@MainActor () -> Void)? = nil,
    openAccounts: (@MainActor () -> Void)? = nil,
    openDeletedFiles: (@MainActor () -> Void)? = nil,
    onChooseLocation: @escaping @MainActor () -> Void = {},
    isSpacesTab: Bool = false,
    clearQueryRequest: UUID? = nil,
    fileChecksRequest: UUID? = nil,
    nativeFolderRequest: NativeFolderRequest? = nil,
    folderAddRequest: FolderAddRequest? = nil,
    consumeFolderAddRequest: (@MainActor (UUID) -> Void)? = nil,
    sharedFolderSort: Binding<BrowserFolderSort>? = nil,
    recentOpenRequest: RecentFileOpenRequest? = nil,
    acceptRecentOpen: (@MainActor (RecentFileOpenRequest) -> Void)? = nil,
    consumeRecentOpenRequest: (@MainActor (UUID) -> Bool)? = nil
  ) {
    self.showSavedItems = showSavedItems
    self.openNavigationMenu = openNavigationMenu
    self.openAccounts = openAccounts
    self.openDeletedFiles = openDeletedFiles
    self.onChooseLocation = onChooseLocation
    self.isSpacesTab = isSpacesTab
    self.clearQueryRequest = clearQueryRequest
    self.fileChecksRequest = fileChecksRequest
    self.nativeFolderRequest = nativeFolderRequest
    self.folderAddRequest = folderAddRequest
    self.consumeFolderAddRequest = consumeFolderAddRequest
    self.sharedFolderSort = sharedFolderSort
    self.recentOpenRequest = recentOpenRequest
    self.acceptRecentOpen = acceptRecentOpen
    self.consumeRecentOpenRequest = consumeRecentOpenRequest
  }

  private var defaultFolderSort: Binding<BrowserFolderSort> { sharedFolderSort ?? $localFolderSort }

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

  private var usesFileActionsPanel: Bool { usesCompactFilesChrome && !usesInlineActions }

  private var fileActionsPanelTarget: FileActionsTarget? {
    guard usesFileActionsPanel, canUseFileActionsPanel,
      actions.isCurrent(in: store, active: true)
    else { return nil }
    return actions.target
  }

  private var canUseFileActionsPanel: Bool {
    guard scenePhase == .active, !drawerOpen, let sceneID else { return false }
    return store.appLock.ownerSceneRevision(sceneID) != nil
  }

  private var fileDisplay: BrowserFileDisplay { fileDisplayPreferences.options }
  private var fileLayout: BrowserFileLayout {
    folderDisplayOverrides.layout ?? fileDisplayPreferences.layout
  }

  private var folderSort: BrowserFolderSort {
    folderDisplayOverrides.sort ?? defaultFolderSort.wrappedValue
  }

  private var folderDisplayOverrides: BrowserFolderDisplayOverrides {
    folderPreferences.overrides(for: currentFolderPreferenceScope)
  }

  private var currentFolderPreferenceScope: BrowserFolderPreferenceScope? {
    guard store.contentIsReady, folderQuery.isEmpty, let account = store.selectedAccount,
      let space = store.selectedSpace, store.spaces.contains(space),
      let folder = store.folder, let breadcrumb = store.breadcrumbs.last,
      breadcrumb.url.absoluteString.utf8.elementsEqual(folder.absoluteString.utf8)
    else { return nil }
    return BrowserFolderPreferenceScope(
      accountID: account.id, space: space, folderID: breadcrumb.itemID)
  }

  private var folderQuery: String {
    search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : search
  }

  private var currentFilterScope: FolderQuickFilterScope? {
    guard store.contentIsReady, store.folderSignInFailure == nil,
      let account = store.selectedAccount,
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

  private var activeTimeline: FolderQuickFilter.Timeline? {
    isSelectingFiles ? nil : activeFolderFilter.timeline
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
    // Keep these read-only destinations in the admitted browser window.
    let navigation = AnyView(
      accountAndItemSheets.navigationDestination(isPresented: referenceRoutePresented) {
        referenceDestination
          .toolbar(.visible, for: .navigationBar)
          .navigationBarTitleDisplayMode(.inline)
          .navigationBarBackButtonHidden()
          .opaqueNavigationBarOnModernIOS()
      })
    return
      navigation
      .modifier(
        PermanentLinkConfirmation(
          pending: $permanentLink, blocked: drawerOpen, presenter: fileCopyShare)
      )
      .confirmationDialog(
        "Remove selected downloads?",
        isPresented: Binding(
          get: { pendingLocalRemoval != nil }, set: { if !$0 { pendingLocalRemoval = nil } }),
        presenting: pendingLocalRemoval
      ) { removal in
        Button("Remove downloads", role: .destructive) { clearSelectedLocalCopies(removal) }
      } message: { removal in
        Text("\(removal.records.count) selected")
        Text("Remove the selected saved copies from this device.")
      }
      .alert(
        "Downloaded files",
        isPresented: Binding(
          get: { localRemovalResult != nil }, set: { if !$0 { localRemovalResult = nil } })
      ) {
        Button("Close", role: .cancel) { localRemovalResult = nil }
      } message: {
        if let result = localRemovalResult {
          Text("Removed \(result.removed) of \(result.removed + result.notRemoved) downloads.")
          if result.notRemoved > 0 { Text("Refresh the list and try again.") }
        }
      }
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
    let target = fileActionsPanelTarget
    return ZStack {
      if let scope = openLinkScope, scope == currentToolbarScope,
        store.folderSignInFailure == nil
      {
        BrowserOpenPermanentLink(
          scope: scope,
          isCurrent: { openLinkScope == scope && currentToolbarScope == scope && !drawerOpen },
          close: { openLinkScope = nil },
          open: { item in
            guard openLinkScope == scope, currentToolbarScope == scope, !drawerOpen else { return }
            openLinkScope = nil
            activate(item)
          })
      } else if let fileCheck, fileCheck == currentToolbarScope,
        store.folderSignInFailure == nil
      {
        fileChecks(fileCheck)
      } else {
        filesPage
          .allowsHitTesting(target == nil)
          .accessibilityHidden(target != nil)
        if let target { compactFileActionsPanel(target) }
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Files")
  }

  private func fileChecks(_ scope: BrowserToolbarScope) -> some View {
    let display = fileDisplay
    let filter = activeFolderFilter
    let query = folderQuery
    let now = Date.now
    let space = store.selectedSpace
    return BrowserLocalChecks(
      startsWithSearch: checksStartWithSearch, items: visibleItems,
      canCheckCloud: !store.isUITest && scope.folderID != nil
        && (space?.isPersonal == true || space?.isProject == true),
      preferCloud: checksPreferCloud,
      showHidden: display.showHidden,
      includesFile: { display.includes($0, matching: query) && filter.includes($0, at: now) },
      isCurrent: {
        fileCheck == scope && currentToolbarScope == scope && !drawerOpen
      },
      close: { fileCheck = nil },
      open: { item in
        guard currentToolbarScope == scope, fileCheck == scope, !drawerOpen,
          !item.isFolder, !item.isEncryptedBoundary,
          visibleItems.contains(where: { FileVersionsContext.sameCapturedItem($0, item) }),
          store.fileVersionsContext(for: item) != nil
        else { return }
        fileCheck = nil
        activate(item)
      })
  }

  private var filesPage: some View {
    VStack(spacing: 0) {
      filesHeader
      if let fileBatch, fileBatch.scope == currentToolbarScope {
        FileBatchDownloadStatus(download: store.ordinaryFileDownloads, scopeID: fileBatch.id) {
          closeFileBatch()
        }
      }
      if let favoriteBatch, favoriteBatch.scope == currentToolbarScope {
        favoriteStatus(favoriteBatch)
      }
      if store.loading { ProgressView().padding(8).accessibilityLabel("Loading files") }
      OnlinePreviewStatusView(
        model: store.onlinePreview, accountID: store.selectedAccount?.id,
        onRetry: { id in
          guard scenePhase == .active, currentToolbarScope != nil else { return }
          store.retryOnlinePreview(id)
        }
      ) {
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
      if let context = inlineAccountSearch {
        SearchView(
          context: context, initialPattern: folderQuery, includesSavedCopies: true, inline: true,
          isPresentationCurrent: { inlineAccountSearch?.id == context.id },
          returnToFolder: folderSearchReturn(for: context, inline: true),
          openDownloadedTextSearch: downloadedTextSearchAction(for: context)
        ) {
          onChooseLocation()
          inlineAccountSearch = nil
          search = ""
        }
      } else {
        browseSurface
      }
    }
    .background(alignment: .topTrailing) {
      BrowserFileCopyAnchor(model: fileCopyShare)
        .frame(width: 1, height: 1)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
    .background {
      if wallpaper != nil {
        RaiunWallpaperCanvas()
          .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
          .accessibilityRepresentation { EmptyView() }
      }
    }
    .background(theme.canvas, ignoresSafeAreaEdges: .all)
  }

  private func compactFileActionsPanel(_ target: FileActionsTarget) -> some View {
    GeometryReader { viewport in
      ZStack(alignment: .bottom) {
        Button {
          actions.dismiss(target.id)
        } label: {
          Color.black.opacity(0.34).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHidden(true)
        FileActionsSheet(
          itemName: target.item.name, cancel: { actions.dismiss(target.id) },
          presentation: .compactPanel
        ) {
          itemActions(target.item, presentation: target)
        }
        .frame(maxWidth: max(0, min(440, viewport.size.width - 24)))
        .frame(maxHeight: max(0, min(460, viewport.size.height - 24)))
        .padding(.bottom, 12)
      }
    }
  }

  private var filesHeader: some View {
    VStack(spacing: 0) {
      if isSelectingFiles {
        fileSelectionBar
      } else {
        topSearchBar
      }
      if inlineAccountSearch == nil {
        // Keep the selected glass treatment on the top bar. The location and
        // sort labels below it need a stable surface over any wallpaper.
        VStack(spacing: 0) {
          if store.selectedSpace != nil {
            if !hasCompactPersonalRoot { allSpacesButton(iconOnly: false) }
            folderBreadcrumb
          } else if usesCompactFilesChrome && !showsCompactSpacesRoot {
            compactLocationsHeader
          }
          if !isSelectingFiles && (!usesCompactFilesChrome || store.selectedSpace != nil) {
            browseToolbar
          }
        }
        .background(theme.surface)
      }
    }
    .background {
      RaiunChromeBackground(finish: RaiunSurfaceFinish(rawValue: topBarFinish) ?? .opaque)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("File browser controls")
  }

  private var browseSurface: some View {
    let visibleToolbar = toolbarPresentation.flatMap { presentation in
      currentToolbarScope == presentation.scope ? presentation : nil
    }
    let showsAddCard = usesCompactAdd && visibleToolbar?.kind == .add
    let showsAddButton = usesCompactAdd && !searchFocused && !isSelectingFiles
    let dockClearance = dockProbeClearance
    let addClearance =
      dockClearance != nil && showsAddButton
      ? RaiunCompactAddButton.size + 2 * RaiunCompactAddButton.verticalPadding : 0
    let surface = VStack(spacing: 0) {
      ZStack(alignment: .bottomTrailing) {
        browserRegion(addClearance: addClearance).scrollDismissesKeyboard(.interactively)
          .opacity(visibleToolbar == nil || showsAddCard ? 1 : 0)
          .allowsHitTesting(visibleToolbar == nil)
          .accessibilityHidden(visibleToolbar != nil)
        if let visibleToolbar {
          if showsAddCard {
            GeometryReader { viewport in
              toolbarPanel(visibleToolbar, compactAdd: true)
                .frame(
                  width: min(310, max(0, viewport.size.width - 32)),
                  height: min(334, max(0, viewport.size.height - 8))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 16)
            }
            .padding(.bottom, (dockClearance ?? 0) + addClearance)
          } else {
            toolbarPanel(visibleToolbar)
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      if showsAddButton && dockClearance == nil {
        compactAddButton
      }
    }
    #if DEBUG
      return surface.overlay(alignment: .bottom) {
        if showsAddButton, let dockClearance, dockClearance > 0 {
          compactAddButton.padding(.bottom, dockClearance)
        }
      }
    #else
      return surface
    #endif
  }

  private var dockProbeClearance: CGFloat? {
    #if DEBUG
      dockRowBoundary == .unrestricted ? nil : dockRowBoundary.clearance
    #else
      nil
    #endif
  }

  private func browserRegion(addClearance: CGFloat) -> some View {
    #if DEBUG
      browserContent.environment(\.raiunDockRowBoundary, dockRowBoundary.reserving(addClearance))
    #else
      browserContent
    #endif
  }

  private var observedFiles: AnyView {
    // Bound the concrete SwiftUI types. One long modifier chain exhausted the
    // Swift metadata decoder stack when Files opened on a physical iPhone SE.
    let content = AnyView(filesLayout)
    let navigation = AnyView(
      content
        .navigationTitle(store.breadcrumbs.last.map { Text(verbatim: $0.name) } ?? Text("Spaces"))
        .navigationBarTitleDisplayMode(horizontalSizeClass == .compact ? .inline : .automatic)
        .opaqueNavigationBarOnModernIOS()
        .toolbar(usesCompactFilesChrome ? .hidden : .automatic, for: .navigationBar)
        .onReceive(store.objectWillChange) { _ in actions.dismiss() }
        .onReceive(store.ordinaryFileDownloads.$running) { batchRunning = $0 }
        .onChange(of: usesInlineActions) { _, inline in
          if inline {
            actions.dismiss()
            fileCopyShare.invalidate()
            fileOpeningChoice = nil
            pendingFileOpeningChoice = nil
          }
        }
        .onChange(of: usesFileActionsPanel) { _, _ in actions.dismiss() }
        .onChange(of: sceneID) { _, _ in actions.dismiss() }
        .modifier(AppLockFileActionsInvalidation(access: store.appLock, actions: $inlineActions)))
    let selection = AnyView(
      navigation
        .onChange(of: search) { _, _ in
          inlineActions.clear()
          toolbarPresentation = nil
        }
        .onChange(of: drawerOpen) { _, open in
          if open {
            openLinkScope = nil
            fileCheck = nil
            searchFocused = false
            inlineAccountSearch = nil
            toolbarPresentation = nil
            actions.dismiss()
            clearFileSelection()
            closeFavoriteBatch()
          }
        }
        .onChange(of: clearQueryRequest) { _, _ in
          openLinkScope = nil
          fileCheck = nil
          clearFileSelection()
          searchExpanded = false
          search = ""
          searchFocused = false
          inlineAccountSearch = nil
          toolbarPresentation = nil
        }
        .onChange(of: nativeFolderRequest?.id) { _, _ in applyFolderRequest() }
        .onChange(of: fileChecksRequest) { _, request in
          guard request != nil, !drawerOpen, !fileBatchIsRunning,
            let scope = currentToolbarScope, scope.folder != nil,
            store.folderSignInFailure == nil
          else { return }
          searchFocused = false
          toolbarPresentation = nil
          checksPreferCloud = false
          checksStartWithSearch = false
          fileCheck = scope
        }
        .task(id: folderAddRequest?.id) {
          openRequestedAddMenu()
        }
        .task(id: filesVisible && referenceRoute == nil ? recentOpenRequest?.id : nil) {
          openRequestedRecentFile()
        }
        .onChange(of: currentToolbarScope) { _, scope in
          if openLinkScope != scope { openLinkScope = nil }
          if fileCheck != scope { fileCheck = nil }
          if toolbarPresentation?.scope != scope { toolbarPresentation = nil }
          if selectionScope != scope { clearFileSelection() }
          if fileBatch?.scope != scope { withdrawFileBatch() }
          if favoriteBatch?.scope != scope { closeFavoriteBatch() }
        }
        .onChange(of: store.items) { _, _ in
          openLinkScope = nil
          pendingLocalRemoval = nil
          if isSelectingFiles { selectedFiles.removeAll { !$0.isCurrent(in: store) } }
        }
        .onChange(of: store.folderSignInFailure) { _, failure in
          if failure != nil {
            openLinkScope = nil
            fileCheck = nil
          }
        }
        .onChange(of: currentFilterScope) { _, scope in
          if folderFilter?.scope != scope { folderFilter = nil }
          searchFocused = false
          searchExpanded = false
          search = ""
        }
        .onChange(of: fileLayout) { _, _ in inlineActions.clear() }
        .onChange(of: store.selectedAccount?.id) { _, _ in localFolderSort = BrowserFolderSort() })
    return AnyView(
      selection
        .onChange(of: store.contextGeneration) { _, _ in
          bulkMutation = nil
          bulkFilesCopy = nil
          accountInformation = nil
          inlineAccountSearch = nil
          fileCopyShare.invalidate()
          thumbnails.invalidate()
          notificationShares = nil
          projectSpaceCreation?.close()
          projectSpaceCreation = nil
          projectSpacesToRefresh = nil
          projectSpaceEdit?.close()
          projectSpaceEdit = nil
          draftDestination = nil
          cloudNote = nil
          draftHandoff = nil
          fileOpeningChoice = nil
          pendingFileOpeningChoice = nil
        }
        .onChange(of: scenePhase) { _, phase in
          if phase != .active {
            bulkMutation = nil
            accountInformation = nil
            inlineAccountSearch = nil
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
            projectSpaceEdit?.close()
            projectSpaceEdit = nil
            draftDestination = nil
            cloudNote = nil
            draftHandoff = nil
            fileOpeningChoice = nil
            pendingFileOpeningChoice = nil
          }
        }
        .onAppear { filesVisible = true }
        .onDisappear {
          filesVisible = false
          bulkMutation = nil
          bulkFilesCopy = nil
          openLinkScope = nil
          fileCheck = nil
          clearFileSelection()
          withdrawFileBatch()
          closeFavoriteBatch()
          searchFocused = false
          toolbarPresentation = nil
          fileCopyShare.invalidate()
          actions.dismiss()
          // A departed history sheet cannot hand work to a departed Browser.
          versionPreview.invalidatePending()
          thumbnails.invalidate()
          fileOpeningChoice = nil
          pendingFileOpeningChoice = nil
        })
  }

  @ToolbarContentBuilder
  private var filesToolbar: some ToolbarContent {
    ToolbarItemGroup(placement: .keyboard) {
      Spacer()
      Button("Done") { searchFocused = false }
        .accessibilityLabel("Dismiss search keyboard")
    }
    ToolbarItemGroup(placement: .topBarLeading) {
      if !usesCompactFilesChrome && store.selectedSpace != nil {
        Button {
          goToParent()
        } label: {
          Label("Back", systemImage: "chevron.left")
        }
      }
    }
    ToolbarItemGroup(placement: .topBarTrailing) {
      if !usesCompactFilesChrome && store.selectedSpace == nil && store.selectedAccount != nil {
        refreshLocationsButton
      }
    }
  }

  private var fileOperationSheets: AnyView {
    let itemPresentations = AnyView(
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
        .fullScreenCover(item: $addAccount) { request in
          LoginView(
            initialServer: request.server, prefersAppPassword: request.prefersAppPassword,
            showsCancel: true, reauthorizing: request.reauthorizing)
        }
        .sheet(item: $accountInformation) { context in
          NavigationStack {
            AccountInformationView(context: context)
              .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                  Button("Close") { accountInformation = nil }
                }
              }
          }
        }
        .sheet(item: $pendingRename) { target in
          RenameItemView(target: target) { search = "" }
        })
    let transferPresentations = AnyView(
      itemPresentations
        .sheet(item: $uploadDestination) {
          UploadItemView(destination: $0, usesFullScreenPicker: false)
        }
        .fullScreenCover(item: $fullScreenUploadDestination) {
          UploadItemView(destination: $0, usesFullScreenPicker: true)
        }
        .sheet(item: $folderOfflineDownload) { access in
          FolderOfflineDownloadSheet(access: access, downloads: store.ordinaryFileDownloads)
        }
        .fullScreenCover(item: $scanDestination) { DocumentScanView(destination: $0) }
        .sheet(item: $draftDestination) {
          PrepareNewTextDraftView(destination: $0.folder, kind: $0.kind)
        }
        .sheet(item: $cloudNote) { LocalOCNoteView(cloudSelection: $0) }
        .sheet(item: $draftHandoff) { ReceiveDraftView(selection: $0) }
        .sheet(item: $backupDestination) { FolderBackupSetupView(destination: $0) }
        .sheet(item: $photoBackupDestination) { destination in
          PhotoBackupReviewView(destination: destination, runs: store.folderBackupRuns)
        }
        .sheet(item: $incomingShareDestination) { IncomingSharesView(destination: $0) }
        .sheet(item: $relocation) { RelocateItemView(target: $0) }
        .sheet(item: $bulkMutation) { BulkFileMutationView(review: $0) }
        .sheet(item: $bulkFilesCopy) { BulkFilesCopyView(review: $0) })
    #if RAIUN_VAULT_LINKED
      return AnyView(
        transferPresentations.sheet(item: $vaultBrowser) { presentation in
          EncryptedSpaceBrowserView(model: store.encryptedSpaceBrowser, presentation: presentation)
        })
    #else
      return transferPresentations
    #endif
  }

  private var accountAndItemSheets: AnyView {
    let spacePresentations = AnyView(
      fileOperationSheets
        .sheet(item: $projectSpaceEdit) { access in
          ProjectSpaceEditSheet(access: access)
        })
    let accountPresentations = AnyView(
      spacePresentations
        .sheet(item: $accountSearch) { context in
          SearchView(
            context: context, initialPattern: folderQuery, includesSavedCopies: true,
            returnToFolder: folderSearchReturn(for: context, inline: false)
          ) {
            onChooseLocation()
            search = ""
          }
        }
        .sheet(item: $accountNotifications, onDismiss: showSharesFromNotification) { context in
          NotificationsView(context: context) {
            guard scenePhase == .active, store.notificationsContextIsCurrent(context) else {
              return
            }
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
        })
    return AnyView(
      accountPresentations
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
          TextFileEditorView(target: context, opensInPreview: markdownReadingID == context.id)
        }
        .sheet(item: $nativePreview) { context in
          NativeFilePreviewView(target: context)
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
        })
  }

  private var referenceRoutePresented: Binding<Bool> {
    Binding(get: { referenceRoute != nil }, set: { if !$0 { referenceRoute = nil } })
  }

  @ViewBuilder private var referenceDestination: some View {
    switch referenceRoute {
    case .favorites(let context):
      FavoritesView(context: context, showsClose: true) { search = "" }
    case .recents(let context):
      RecentsView(
        context: context, showsClose: true,
        onOpen: acceptRecentOpen == nil ? nil : closeRecentsAndOpenFile
      ) { search = "" }
    case .details(let request):
      ItemDetailsView(request: request, display: fileDisplay) { referenceRoute = nil }
    case nil:
      EmptyView()
    }
  }

  private func closeRecentsAndOpenFile(_ request: RecentFileOpenRequest) {
    guard case .recents = referenceRoute, scenePhase == .active,
      request.isCurrent(in: store, scene: sceneID)
    else { return }
    referenceRoute = nil
    acceptRecentOpen?(request)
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

  private func allSpacesButton(iconOnly: Bool) -> some View {
    Button {
      guard scenePhase == .active else { return }
      search = ""
      searchFocused = false
      onChooseLocation()
      store.showSpaceLocations()
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "externaldrive.badge.icloud")
          .font(.system(size: 20)).accessibilityHidden(true)
        if !iconOnly {
          Text(verbatim: store.breadcrumbs.last?.name ?? store.selectedSpace?.name ?? "")
            .font(.headline)
            .foregroundStyle(Color(uiColor: .label))
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 0)
          Image(systemName: "chevron.down")
            .font(.system(size: 12)).accessibilityHidden(true)
        }
      }
      .frame(minWidth: 44, minHeight: 44)
    }
    .disabled(store.recoveryRequired || store.recoveryInProgress)
    .accessibilityLabel("All spaces")
    .accessibilityValue(
      Text(verbatim: store.breadcrumbs.last?.name ?? store.selectedSpace?.name ?? "")
    )
    .accessibilityIdentifier("files.all-spaces")
    .frame(maxWidth: iconOnly ? 44 : .infinity, alignment: iconOnly ? .center : .leading)
    .padding(.horizontal, iconOnly ? 0 : 16)
  }

  private var compactLocationsHeader: some View {
    HStack(spacing: 8) {
      Text("Spaces")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("files.locations.title")
      Spacer()
      if store.selectedAccount != nil {
        refreshLocationsButton.labelStyle(.iconOnly)
          .frame(width: 44, height: 44)
      }
    }
    .frame(minHeight: 44)
    .padding(.horizontal, 16)
  }

  private var refreshLocationsButton: some View {
    Button {
      guard let scope = currentToolbarScope else { return }
      Task { @MainActor in
        guard currentToolbarScope == scope else { return }
        await store.refreshSpaces()
      }
    } label: {
      Label("Refresh", systemImage: "arrow.clockwise")
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
    .disabled(currentToolbarScope == nil)
    .accessibilityIdentifier("files.locations.refresh")
  }

  private func goToParent() {
    guard let scope = currentToolbarScope else { return }
    search = ""
    searchFocused = false
    Task { @MainActor in
      guard currentToolbarScope == scope else { return }
      if store.breadcrumbs.count <= 1 { onChooseLocation() }
      await store.goBack()
    }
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
    (!store.isUITest || UploadPickerUITestMode.enabled)
      && (store.selectedSpace != nil || (usesCompactFilesChrome && !isSpaceCreationButton))
      && !store.loading && !store.recoveryRequired && !store.recoveryInProgress
  }

  private var usesCompactAdd: Bool { usesCompactFilesChrome }

  private var usesCompactFilesChrome: Bool { openNavigationMenu != nil }

  private var isSpaceCreationButton: Bool { isSpacesTab && store.selectedSpace == nil }

  private var showsCompactSpacesRoot: Bool { usesCompactFilesChrome && isSpaceCreationButton }

  private var hasCompactPersonalRoot: Bool {
    usesCompactFilesChrome && store.selectedSpace?.isPersonal == true
      && store.breadcrumbs.count == 1
  }

  private var isSelectingFiles: Bool {
    guard let selectionScope else { return false }
    return currentToolbarScope == selectionScope
  }

  private func canSelectForMutation(_ item: CloudItem) -> Bool {
    guard let folder = store.folder ?? store.selectedSpace?.davRoot else { return false }
    return (try? OrdinaryBulkMutationPolicy.validate([item], folder: folder)) != nil
  }

  private var canBatchFiles: Bool {
    guard let folder = store.folder ?? store.selectedSpace?.davRoot else { return false }
    return (try? OrdinaryFileBatchDownloadScope.validate(selectedFiles.map(\.item), folder: folder))
      != nil
  }

  private func reviewBulkMutation(_ operation: BulkFileOperation) {
    guard isSelectingFiles, !fileBatchIsRunning, scenePhase == .active, let sceneID,
      let review = try? BulkFileMutationReview(
        operation: operation, targets: selectedFiles, scene: sceneID, store: store)
    else { return }
    bulkMutation = review
  }

  private func reviewBulkFilesCopy() {
    guard isSelectingFiles, !fileBatchIsRunning, scenePhase == .active, let sceneID,
      let review = try? BulkFilesCopyReview(targets: selectedFiles, scene: sceneID, store: store)
    else { return }
    bulkFilesCopy = review
  }

  private func startFileSelection(_ item: CloudItem? = nil) {
    guard let scope = currentToolbarScope, scope.space != nil, !fileBatchIsRunning else {
      return
    }
    toolbarPresentation = nil
    searchFocused = false
    actions.dismiss()
    inlineActions.clear()
    selectedFiles = []
    selectionScope = scope
    if let item { toggleSelectedFile(item) }
  }

  private func clearFileSelection() {
    pendingLocalRemoval = nil
    localRemovalResult = nil
    selectionScope = nil
    selectedFiles = []
  }

  private func toggleSelectedFile(_ item: CloudItem) {
    guard isSelectingFiles, !fileBatchIsRunning, canSelectForMutation(item),
      let session = store.searchContext(),
      let space = store.selectedSpace
    else { return }
    if let index = selectedFiles.firstIndex(where: { $0.matches(item) }) {
      selectedFiles.remove(at: index)
      return
    }
    guard selectedFiles.count < OrdinaryBulkMutationPolicy.maximumCount else { return }
    let target = FileActionsTarget(session: session, space: space, folder: store.folder, item: item)
    guard target.isCurrent(in: store) else { return }
    selectedFiles.append(target)
  }

  private func saveFileSelection() {
    guard isSelectingFiles, let selectionScope, let sceneID,
      !fileBatchIsRunning,
      selectedFiles.allSatisfy({ $0.isCurrent(in: store) }),
      let batch = try? store.captureOrdinaryFileBatchDownload(
        selectedFiles.map(\.item), scene: sceneID),
      (try? store.ordinaryFileDownloads.start(batch, store: store)) != nil
    else { return }
    fileBatch = BrowserFileBatch(id: batch.id, scope: selectionScope)
    clearFileSelection()
  }

  private var fileBatchIsRunning: Bool { batchRunning || favoriteBatch?.task != nil }

  private func favoriteFileSelection() {
    guard isSelectingFiles, let selectionScope, let sceneID, !fileBatchIsRunning,
      selectedFiles.allSatisfy({ $0.isCurrent(in: store) }),
      let scope = try? store.captureOrdinaryFileFavoriteBatch(
        selectedFiles.map(\.item), scene: sceneID)
    else { return }
    let task = Task { @MainActor in
      let result = await store.addFavorites(scope)
      guard favoriteBatch?.id == scope.id, currentToolbarScope == selectionScope else { return }
      favoriteBatch?.task = nil
      favoriteBatch?.result = result
      if result.status == .completed || result.status == .refreshFailed { clearFileSelection() }
    }
    favoriteBatch = BrowserFavoriteBatch(id: scope.id, scope: selectionScope, task: task)
  }

  private func closeFavoriteBatch() {
    favoriteBatch?.task?.cancel()
    favoriteBatch = nil
  }

  private func favoriteStatus(_ batch: BrowserFavoriteBatch) -> some View {
    HStack(spacing: 8) {
      if let result = batch.result {
        VStack(alignment: .leading, spacing: 2) {
          Text("Added \(result.acknowledged) of \(result.requested) to Favorites")
          if result.status == .refreshFailed {
            Text("Refresh Favorites to show the latest changes.").font(.caption)
          } else if result.status == .stopped {
            Text("Favorites stopped before every selected file was confirmed.").font(.caption)
          }
        }
        Spacer(minLength: 0)
        Button("Close", action: closeFavoriteBatch).frame(minHeight: 44)
      } else {
        ProgressView("Adding to Favorites…")
        Spacer(minLength: 0)
        Button("Cancel", role: .cancel) { favoriteBatch?.task?.cancel() }
          .frame(minHeight: 44)
      }
    }
    .padding(.horizontal)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("files.selection.favorite-status")
  }

  private func closeFileBatch() {
    if let fileBatch { store.ordinaryFileDownloads.clearReport(scopeID: fileBatch.id) }
    fileBatch = nil
  }

  private func withdrawFileBatch() {
    if let fileBatch { store.ordinaryFileDownloads.cancel(scopeID: fileBatch.id) }
    closeFileBatch()
  }

  private func presentLocalRemoval() {
    guard isSelectingFiles, !fileBatchIsRunning, !store.isUITest,
      let toolbar = selectionScope, toolbar == currentToolbarScope,
      !selectedFiles.isEmpty, selectedFiles.allSatisfy({ $0.isCurrent(in: store) }),
      let account = store.selectedAccount, let space = store.selectedSpace,
      scenePhase == .active, let sceneID,
      let revision = store.appLock.ownerSceneRevision(sceneID),
      let admission = try? store.appLock.captureAdmission()
    else { return }
    let records = OfflineDownloadIdentity.matching(
      records: store.library.offline, items: selectedFiles.map(\.item),
      accountID: account.id, spaceID: space.id)
    guard !records.isEmpty else { return }
    localRemovalResult = nil
    pendingLocalRemoval = BrowserLocalRemoval(
      toolbar: toolbar, targets: selectedFiles, records: records,
      accountID: account.id, spaceID: space.id, scene: sceneID,
      sceneRevision: revision, admission: admission)
  }

  private func clearSelectedLocalCopies(_ removal: BrowserLocalRemoval) {
    guard isSelectingFiles, !fileBatchIsRunning, !store.isUITest,
      scenePhase == .active, sceneID == removal.scene,
      currentToolbarScope == removal.toolbar, selectionScope == removal.toolbar,
      store.appLock.ownerSceneRevision(removal.scene) == removal.sceneRevision,
      store.appLock.accepts(removal.admission),
      store.selectedAccount?.id.utf8.elementsEqual(removal.accountID.utf8) == true,
      store.selectedSpace?.id.utf8.elementsEqual(removal.spaceID.utf8) == true,
      removal.targets.allSatisfy({ $0.isCurrent(in: store) }),
      selectedFiles.count == removal.targets.count,
      removal.targets.allSatisfy({ target in selectedFiles.contains { $0.id == target.id } })
    else {
      pendingLocalRemoval = nil
      return
    }
    // Never look up replacement records here: the confirmation owns exact UUIDs.
    let result = store.library.removeOffline(
      removal.records, accountID: removal.accountID, admission: removal.admission)
    clearFileSelection()
    localRemovalResult = result
  }

  private var fileSelectionBar: some View {
    let actionLayout =
      selectionTextSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
      : AnyLayout(HStackLayout(spacing: 12))
    return VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 6) {
        Button("Clear selection", systemImage: "xmark") {
          favoriteBatch?.task?.cancel()
          clearFileSelection()
        }
        .labelStyle(.iconOnly)
        .frame(width: 44, height: 44)
        .accessibilityIdentifier("files.selection.clear")
        Text("\(selectedFiles.count) selected")
          .font(.headline)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Button("Keep offline", systemImage: "arrow.down.circle", action: saveFileSelection)
          .labelStyle(.iconOnly)
          .frame(width: 44, height: 44)
          .disabled(!canBatchFiles || store.isUITest || fileBatchIsRunning)
          .accessibilityIdentifier("files.selection.keep-offline")
        Menu {
          Button("Copy", systemImage: "doc.on.doc") { reviewBulkMutation(.copy) }
          Button("Move", systemImage: "folder") { reviewBulkMutation(.move) }
          Button("Save copies to Files", systemImage: "square.and.arrow.down") {
            reviewBulkFilesCopy()
          }
          .disabled(!canBatchFiles)
          Divider()
          Button(role: .destructive) {
            reviewBulkMutation(.delete)
          } label: {
            Label("Delete", systemImage: "trash")
          }
        } label: {
          Label("More", systemImage: "ellipsis.circle")
            .labelStyle(.iconOnly)
            .frame(width: 44, height: 44)
        }
        .disabled(selectedFiles.isEmpty || store.isUITest || fileBatchIsRunning)
        .accessibilityIdentifier("files.selection.more")
      }
      actionLayout {
        Button(action: favoriteFileSelection) {
          Label("Add to Favorites", systemImage: "star")
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .disabled(!canBatchFiles)
        .accessibilityIdentifier("files.selection.favorite")
        BrowserClearLocalAction(
          library: store.library, items: selectedFiles.map(\.item),
          accountID: store.selectedAccount?.id, spaceID: store.selectedSpace?.id,
          enabled: isSelectingFiles && !selectedFiles.isEmpty && !store.isUITest
            && !fileBatchIsRunning,
          select: presentLocalRemoval)
      }
      .font(.callout)
      .padding(.horizontal, 8)
      .disabled(selectedFiles.isEmpty || store.isUITest || fileBatchIsRunning)
    }
    .padding(.horizontal, 8)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("files.selection.toolbar")
  }

  private var compactAddButton: some View {
    let open = !isSpaceCreationButton && toolbarPresentation?.kind == .add
    let title: LocalizedStringKey = isSpaceCreationButton ? "Create Space" : open ? "Close" : "Add"
    let enabled =
      currentToolbarScope != nil
      && (isSpaceCreationButton ? !store.loading && !store.isUITest : addActionsAvailable)
    return RaiunCompactAddButton(
      title: title, identifier: isSpaceCreationButton ? "spaces.create" : "files.add",
      isEnabled: enabled, isExpanded: open
    ) {
      if isSpaceCreationButton {
        openProjectSpaceCreation()
      } else {
        toggleToolbar(.add)
      }
    }
  }

  private func openProjectSpaceCreation() {
    guard scenePhase == .active, currentToolbarScope != nil else { return }
    projectSpaceCreation = store.projectSpaceCreationAccess(in: sceneID)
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

  private func openRequestedAddMenu() {
    guard !Task.isCancelled, let request = folderAddRequest else { return }
    defer { consumeFolderAddRequest?(request.id) }
    guard scenePhase == .active, sceneID == request.scene,
      store.appLock.ownerSceneRevision(request.scene) == request.sceneRevision,
      store.folderDestinationIsCurrent(request.destination), toolbarPresentation?.kind != .add
    else { return }
    toggleToolbar(.add)
  }

  private func openRequestedRecentFile() {
    guard !Task.isCancelled, filesVisible, referenceRoute == nil, let request = recentOpenRequest,
      consumeRecentOpenRequest?(request.id) == true
    else { return }
    guard scenePhase == .active, !drawerOpen, request.isCurrent(in: store, scene: sceneID) else {
      return
    }
    activate(request.target.item)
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

  private func toolbarPanel(
    _ presentation: BrowserToolbarPresentation, compactAdd: Bool = false
  ) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 4) {
        if compactAdd, let folder = store.breadcrumbs.last?.name ?? store.selectedSpace?.name {
          Text("Add to: \(folder)").font(.headline).accessibilityAddTraits(.isHeader)
          Divider()
        } else {
          Text(presentation.kind.title).font(.headline).accessibilityAddTraits(.isHeader)
        }
        if !compactAdd, presentation.kind != .sort, let account = store.selectedAccount {
          Text(verbatim: account.displayName)
          Text(verbatim: account.server.host ?? "")
            .font(.caption).foregroundStyle(theme.mutedText)
        }
        switch presentation.kind {
        case .history: historyActions(presentation)
        case .add: addActions(presentation)
        case .sort: folderSortActions(presentation)
        }
        Button("Close") { toolbarPresentation = nil }
          .accessibilityIdentifier(presentation.kind.closeID)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding()
      .buttonStyle(BrowserToolbarButtonStyle())
    }
    .background {
      if compactAdd {
        RaiunMenuBackground()
          .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(theme.divider) }
      } else {
        RaiunMenuBackground()
      }
    }
    .clipShape(.rect(cornerRadius: compactAdd ? 18 : 0))
    .accessibilityIdentifier(presentation.kind.panelID)
  }

  @ViewBuilder private func folderSortActions(_ presentation: BrowserToolbarPresentation)
    -> some View
  {
    let scope = currentFolderPreferenceScope
    let overrides = folderPreferences.overrides(for: scope)
    let sort = overrides.sort ?? defaultFolderSort.wrappedValue
    FolderSortOptions(sort: sort) { selection in
      guard currentFolderPreferenceScope == scope, folderDisplayOverrides == overrides,
        folderSort == sort, store.folderSignInFailure == nil
      else { return }
      performToolbarAction(presentation) {
        if let scope {
          var updated = overrides
          updated.sort = selection
          folderPreferences.set(updated, for: scope)
        } else {
          defaultFolderSort.wrappedValue = selection
        }
      }
    }
    if let scope, !overrides.isEmpty {
      Button("Reset folder view and sort", systemImage: "arrow.counterclockwise") {
        guard currentFolderPreferenceScope == scope, folderDisplayOverrides == overrides,
          store.folderSignInFailure == nil
        else { return }
        performToolbarAction(presentation) {
          folderPreferences.set(BrowserFolderDisplayOverrides(), for: scope)
        }
      }
      .disabled(store.folderSignInFailure != nil)
      .accessibilityIdentifier("files.reset-folder-view-sort")
    }
  }

  @ViewBuilder private func historyActions(_ scope: BrowserToolbarPresentation) -> some View {
    if scope.scope.space != nil, visibleItems.contains(where: canSelectForMutation) {
      Button("Select items", systemImage: "checkmark.circle") {
        performToolbarAction(scope) { startFileSelection() }
      }
      .disabled(fileBatchIsRunning)
      .accessibilityIdentifier("files.selection.start")
    }
    #if RAIUN_VAULT_LINKED
      if !store.isUITest {
        Button("Encrypted Spaces", systemImage: "lock") {
          performToolbarAction(scope) {
            guard scenePhase == .active, let sceneID else { return }
            vaultBrowser = store.encryptedSpaceBrowser.start(in: store, ownerScene: sceneID)
          }
        }
        .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
        if let space = store.selectedSpace, let parent = store.breadcrumbs.last {
          Button("Encrypted Folders", systemImage: "lock") {
            performToolbarAction(scope) {
              guard scenePhase == .active, let sceneID else { return }
              let folder = EncryptedSpaceBrowser.FolderParent(
                space: space, url: parent.url, id: parent.itemID)
              vaultBrowser = store.encryptedSpaceBrowser.start(
                in: store, folderParent: folder, ownerScene: sceneID)
            }
          }
          .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
          .accessibilityIdentifier("files.encrypted-folders")
        }
      }
    #endif
    if store.selectedSpace == nil && !store.isUITest {
      Button("Create Space", systemImage: "externaldrive.badge.plus") {
        performToolbarAction(scope) { openProjectSpaceCreation() }
      }
      .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
      .accessibilityIdentifier("files.create-space")
    }
    Button("Recents", systemImage: "clock") {
      performToolbarAction(scope) {
        referenceRoute = store.recentContext().map(ReferenceRoute.recents)
      }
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
      performToolbarAction(scope) {
        referenceRoute = store.searchContext().map(ReferenceRoute.favorites)
      }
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
        performToolbarAction(scope) {
          if let openDeletedFiles {
            openDeletedFiles()
          } else {
            spaceTrash = store.trashContext()
          }
        }
      }
      .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
      .accessibilityIdentifier("files.deleted-files")
      if scope.scope.folder != nil && store.folderSignInFailure == nil {
        Button("File checks", systemImage: "doc.text.magnifyingglass") {
          performToolbarAction(scope) {
            searchFocused = false
            checksPreferCloud = false
            checksStartWithSearch = false
            fileCheck = scope.scope
          }
        }
        .disabled(fileBatchIsRunning)
        .accessibilityIdentifier("files.local-checks")
        if !store.isUITest, let space = store.selectedSpace,
          space.isPersonal == true || space.isProject == true
        {
          Button("Open permanent link", systemImage: "link") {
            performToolbarAction(scope) {
              searchFocused = false
              openLinkScope = scope.scope
            }
          }
          .disabled(fileBatchIsRunning)
          .accessibilityIdentifier("files.open-permanent-link")
        }
      }
    }
  }

  @ViewBuilder private func addActions(_ presentation: BrowserToolbarPresentation) -> some View {
    if store.selectedSpace != nil {
      BrowserFolderAddMenu(
        canCreate: scenePhase == .active && store.folderDestination() != nil,
        choose: { kind in
          performToolbarAction(presentation) { createDraft(kind) }
        },
        actions: { folderAddActions(presentation) })
    } else if !store.isUITest {
      Button("Create Space", systemImage: "externaldrive.badge.plus") {
        performToolbarAction(presentation) { openProjectSpaceCreation() }
      }
      .accessibilityIdentifier("files.add.create-space")
    }
  }

  @ViewBuilder private func folderAddActions(_ presentation: BrowserToolbarPresentation)
    -> some View
  {
    Button("Upload file", systemImage: "arrow.up.doc") {
      performToolbarAction(presentation) {
        guard let account = store.selectedAccount, let space = store.selectedSpace else { return }
        let destination = UploadDestination(
          account: account, space: space, folder: store.folder,
          folderItemID: store.breadcrumbs.last?.itemID, generation: store.contextGeneration)
        if horizontalSizeClass == .regular {
          uploadDestination = destination
        } else {
          fullScreenUploadDestination = destination
        }
      }
    }
    .accessibilityIdentifier("files.add.upload")
    Button("Scan", systemImage: "doc.viewfinder") {
      performToolbarAction(presentation) {
        guard scenePhase == .active else { return }
        scanDestination = store.folderDestination()
      }
    }
    .disabled(scenePhase != .active || store.folderDestination() == nil)
    .accessibilityIdentifier("files.add.scan")
    Button("Create folder", systemImage: "folder.badge.plus") {
      performToolbarAction(presentation) { newFolder = true }
    }
    .disabled(store.isUITest)
    .accessibilityIdentifier("files.add.create-folder")
    if !store.isUITest {
      Button("Create Space", systemImage: "externaldrive.badge.plus") {
        performToolbarAction(presentation) { openProjectSpaceCreation() }
      }
      .disabled(store.folderDestination() == nil)
      .accessibilityIdentifier("files.add.create-space")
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
      .background(theme.surface)
      .id(scope)
      .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
    }
  }

  private var browseToolbar: some View {
    let toolbarScope = currentToolbarScope
    let preferenceScope = currentFolderPreferenceScope
    let overrides = folderPreferences.overrides(for: preferenceScope)
    let layout = overrides.layout ?? fileDisplayPreferences.layout
    return BrowserBrowseToolbar(
      compact: usesCompactFilesChrome, hasFolder: store.selectedSpace != nil,
      showsAdd: store.selectedSpace != nil && !usesCompactAdd, layout: layout,
      timeline: activeTimeline,
      historySelected: toolbarPresentation?.kind == .history,
      addSelected: toolbarPresentation?.kind == .add,
      historyEnabled: toolbarScope != nil,
      addEnabled: addActionsAvailable && toolbarScope != nil,
      openHistory: { toggleToolbar(.history) }, openAdd: { toggleToolbar(.add) },
      openParent: usesCompactFilesChrome && store.breadcrumbs.count > 1 ? goToParent : nil,
      toggleLayout: {
        guard let toolbarScope, currentToolbarScope == toolbarScope,
          currentFolderPreferenceScope == preferenceScope, folderDisplayOverrides == overrides,
          fileLayout == layout, store.folderSignInFailure == nil
        else { return }
        searchFocused = false
        toolbarPresentation = nil
        actions.dismiss()
        inlineActions.clear()
        if activeTimeline != nil, let scope = currentFilterScope {
          var filter = activeFolderFilter
          filter.timeline = nil
          folderFilter = ScopedFolderQuickFilter(scope: scope, selection: filter)
        } else if let preferenceScope {
          var updated = overrides
          updated.layout = layout.next
          folderPreferences.set(updated, for: preferenceScope)
        } else {
          fileDisplayPreferences.layout = layout.next
        }
      },
      locationControl: { if hasCompactPersonalRoot { allSpacesButton(iconOnly: true) } },
      sortControl: { folderSortButton })
  }

  @ViewBuilder private var folderSortButton: some View {
    if activeTimeline != nil {
      Label("Date modified", systemImage: "arrow.down")
        .accessibilityValue(Text("Descending"))
    } else if currentFilterScope != nil {
      let sort = folderSort
      Button {
        toggleToolbar(.sort)
      } label: {
        Label(
          sort.criterion.title,
          systemImage: sort.ascending ? "arrow.up" : "arrow.down"
        )
        .foregroundStyle(Color(uiColor: .label))
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: 44)
      }
      .accessibilityLabel("Sort")
      .accessibilityValue(
        Text(sort.criterion.title) + Text(verbatim: " ")
          + Text(sort.ascending ? "Ascending" : "Descending")
      )
      .accessibilityIdentifier("files.folder-sort")
      .accessibilityAddTraits(toolbarPresentation?.kind == .sort ? .isSelected : [])
      .disabled(currentToolbarScope == nil)
    }
  }

  private func downloadedTextSearchAction(
    for context: AccountSearchContext
  ) -> (@MainActor () -> Void)? {
    guard currentToolbarScope?.folder != nil else { return nil }
    return { @MainActor in
      guard inlineAccountSearch?.id == context.id, store.searchContextIsCurrent(context),
        !drawerOpen, !fileBatchIsRunning, let scope = currentToolbarScope,
        scope.folder != nil
      else { return }
      inlineAccountSearch = nil
      checksPreferCloud = false
      checksStartWithSearch = true
      fileCheck = scope
    }
  }

  private func folderSearchReturn(
    for context: AccountSearchContext, inline: Bool
  ) -> (@MainActor (String) -> Void)? {
    guard store.selectedSpace != nil, currentToolbarScope != nil else { return nil }
    return { pattern in
      let presented = inline ? inlineAccountSearch : accountSearch
      guard presented?.id == context.id, store.searchContextIsCurrent(context),
        currentToolbarScope != nil, store.selectedSpace != nil
      else { return }
      search = pattern
      searchExpanded = true
      if inline { inlineAccountSearch = nil } else { accountSearch = nil }
    }
  }

  private var topSearchBar: some View {
    BrowserTopSearchBar(
      searchExpanded: $searchExpanded, query: $search, searchFocused: $searchFocused,
      hasFolder: store.selectedSpace != nil,
      accountActionsEnabled: scenePhase == .active && store.contentIsReady
        && !store.loading && !store.recoveryRequired && !store.recoveryInProgress,
      notificationsOpen: accountNotifications != nil,
      inlineAccountSearchOpen: inlineAccountSearch != nil,
      destinationTitle: showsCompactSpacesRoot ? "Spaces" : nil,
      openMenu: openNavigationMenu == nil ? nil : openBrowseDrawer,
      openAccountSearch: toggleInlineAccountSearch,
      openNotifications: {
        guard scenePhase == .active, currentToolbarScope != nil else { return }
        searchFocused = false
        toolbarPresentation = nil
        accountNotifications = store.notificationsContext()
      },
      accountMenu: { accountMenu },
      destinationAction: {
        if store.selectedAccount != nil {
          refreshLocationsButton.labelStyle(.iconOnly)
            .frame(width: 44, height: 44)
        }
      }
    )
  }

  private func openBrowseDrawer() {
    guard let openNavigationMenu else { return }
    searchFocused = false
    toolbarPresentation = nil
    openNavigationMenu()
  }

  private func openAccountSearch() {
    guard scenePhase == .active, let context = store.searchContext() else { return }
    searchFocused = false
    toolbarPresentation = nil
    if usesCompactFilesChrome {
      inlineAccountSearch = context
    } else {
      accountSearch = context
    }
  }

  private func toggleInlineAccountSearch() {
    if inlineAccountSearch != nil {
      search = ""
      searchExpanded = false
      inlineAccountSearch = nil
      return
    }
    guard currentToolbarScope != nil else { return }
    openAccountSearch()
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
          signInRecoveryButton(for: account)
        }
      }
    }
  }

  private func signInRecoveryButton(for account: SavedAccount) -> some View {
    let scope = currentToolbarScope
    let canReauthorize = account.oauth?.verifiedServerUserID != nil
    return Button(canReauthorize ? LocalizedStringKey("Sign in again") : "Add account") {
      guard let scope, currentToolbarScope == scope, store.selectedAccount == account,
        addAccount == nil
      else { return }
      addAccount = AddAccountRequest(
        server: account.server, prefersAppPassword: account.oauth == nil,
        reauthorizing: canReauthorize ? account : nil)
    }
    .buttonStyle(.bordered)
    .disabled(scope == nil)
    .accessibilityIdentifier(
      canReauthorize ? "files.locations.sign-in-again" : "files.locations.add-account")
  }

  @ViewBuilder private func folderStatus(isEmpty: Bool) -> some View {
    if let failure = store.folderSignInFailure, let account = store.selectedAccount {
      VStack(spacing: 12) {
        Text(failure)
          .multilineTextAlignment(.center)
        signInRecoveryButton(for: account)
      }
      .frame(maxWidth: .infinity)
      .padding()
    } else if isEmpty && !store.loading {
      ContentUnavailableView(emptyFolderTitle, systemImage: "folder")
    }
  }

  @ViewBuilder private var content: some View {
    if store.selectedSpace == nil {
      List {
        if !usesCompactFilesChrome, let account = store.selectedAccount {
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
            .listRowBackground(theme.surface)
          }
        }
        Section {
          if store.spaces.isEmpty && !store.loading {
            emptyLocations
              .listRowBackground(Color.clear)
              .listRowSeparator(.hidden)
          }
          ForEach(store.spaces) { space in
            spaceListRow(space)
          }
        } header: {
          if !showsCompactSpacesRoot { Text("Locations") }
        }
        if case .loaded = store.spaceDiscovery, !store.isUITest {
          Section {
            DisabledProjectSpacesButton()
              .listRowBackground(theme.surface)
          }
        }
      }
      .scrollContentBackground(.hidden)
      .background { RaiunWallpaperCanvas() }
    } else if let timeline = activeTimeline, let scope = currentToolbarScope {
      FolderPhotoTimeline(
        items: visibleItems, includeVideos: timeline == .media, display: fileDisplay,
        thumbnails: thumbnails,
        canInteract: { currentToolbarScope == scope && activeTimeline == timeline && !drawerOpen },
        onOpen: { item in
          guard currentToolbarScope == scope, activeTimeline == timeline, !drawerOpen,
            visibleItems.contains(item), !item.isEncryptedBoundary, !item.isFolder
          else { return }
          activate(item)
        }, header: { folderFilterControls })
    } else if fileLayout == .tiles {
      let listedItems = visibleItems
      ScrollView {
        folderFilterControls
        folderStatus(isEmpty: listedItems.isEmpty)
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 16) {
          ForEach(listedItems) { item in
            if isSelectingFiles {
              gridButton(item)
                .raiunAdmitDockRow()
            } else if usesInlineActions {
              VStack(alignment: .leading, spacing: 4) {
                gridButton(item)
                inlineActionsRow(item)
              }
              .raiunAdmitDockRow()
              .id(Data(item.id.utf8))
            } else {
              VStack(spacing: 0) {
                fileRowContext(item) { gridButton(item) }
                itemActionsButton(item)
              }
              .raiunAdmitDockRow()
            }
          }
        }.padding()
        if !listedItems.isEmpty {
          fileCount(listedItems)
            .padding(.horizontal, 16).padding(.bottom, 12)
            .raiunAdmitDockRow()
        }
      }
      .raiunDockScrollClearance()
      .background { RaiunWallpaperCanvas() }
      .accessibilityIdentifier("files.grid")
    } else {
      let listedItems = visibleItems
      List {
        folderFilterControls
          .listRowInsets(EdgeInsets())
          .listRowBackground(Color.clear)
          .listRowSeparator(.hidden)
        folderStatus(isEmpty: listedItems.isEmpty)
          .listRowSeparator(.hidden)
        ForEach(listedItems) { item in
          if isSelectingFiles {
            selectableFileRow(item)
              .raiunAdmitDockRow()
              .listRowSeparator(showFileRowDividers ? .visible : .hidden)
              .listRowBackground(selectionBackground(for: item))
              .listRowSeparatorTint(theme.divider)
          } else if usesInlineActions {
            inlineActionsRow(item, compact: true)
              .raiunAdmitDockRow()
              .id(Data(item.id.utf8))
              .listRowInsets(
                EdgeInsets(
                  top: fileLayout == .condensed ? 2 : 4, leading: 16,
                  bottom: fileLayout == .condensed ? 2 : 4, trailing: 16)
              )
              .listRowSeparator(showFileRowDividers ? .visible : .hidden)
              .listRowBackground(theme.surface)
              .listRowSeparatorTint(theme.divider)
          } else {
            fileRowContext(item) {
              HStack(spacing: 8) {
                let primary = Button {
                  activate(item)
                } label: {
                  FileRow(
                    item: item, thumbnails: store.isUITest ? nil : thumbnails,
                    display: fileDisplay, condensed: fileLayout == .condensed
                  )
                  .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                  .contentShape(Rectangle())
                }
                filePrimaryButton(primary, item: item)
                  .accessibilityIdentifier("files.item.\(item.id)")
                itemActionsButton(item)
              }
            }
            .raiunAdmitDockRow()
            .listRowInsets(
              usesCompactFilesChrome
                ? EdgeInsets(top: 2, leading: 16, bottom: 4, trailing: 16) : nil
            )
            .listRowSeparator(showFileRowDividers ? .visible : .hidden)
            .listRowBackground(theme.surface)
            .listRowSeparatorTint(theme.divider)
          }
        }
        if !listedItems.isEmpty {
          fileCount(listedItems)
            .raiunAdmitDockRow()
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
      }
      .listStyle(.plain)
      .environment(\.defaultMinListRowHeight, 44)
      .contentMargins(.top, 0, for: .scrollContent)
      .raiunDockScrollClearance()
      .scrollContentBackground(.hidden)
      .background { RaiunWallpaperCanvas() }
      .accessibilityIdentifier("files.list")
      .accessibilityLabel("File list")
    }
  }

  @ViewBuilder private func spaceListRow(_ space: CloudSpace) -> some View {
    if usesCompactFilesChrome {
      locationRow(space)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(theme.surface, in: RoundedRectangle(cornerRadius: 14))
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    } else {
      locationRow(space)
        .listRowBackground(theme.surface)
    }
  }

  private func locationRow(_ space: CloudSpace) -> some View {
    HStack(spacing: 4) {
      Button {
        onChooseLocation()
        Task { await store.selectSpace(space) }
      } label: {
        SpaceLocationLabel(space: space)
          .frame(
            maxWidth: .infinity, minHeight: usesCompactFilesChrome ? 44 : nil, alignment: .leading
          )
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("files.location.\(space.id)")
      if space.isProject == true && !store.isUITest {
        ProjectSpaceActionsMenu(space: space) { field in openSpaceEdit(field, for: space) }
      }
    }
  }

  private func openSpaceEdit(_ field: ProjectSpaceEditField, for space: CloudSpace) {
    guard scenePhase == .active, projectSpaceEdit == nil else { return }
    projectSpaceEdit = store.projectSpaceEditAccess(for: space, field: field, in: sceneID)
  }

  private func gridButton(_ item: CloudItem) -> some View {
    let selected = isSelectingFiles && fileIsSelected(item)
    let selectedContent = selected ? theme.onSelectedTile : nil
    let primary = Button {
      if isSelectingFiles { toggleSelectedFile(item) } else { activate(item) }
    } label: {
      VStack(alignment: .leading, spacing: 10) {
        HStack(alignment: .top, spacing: 6) {
          Text(verbatim: fileDisplay.name(for: item))
            .font(.callout).foregroundStyle(selectedContent ?? .primary).lineLimit(3)
            .accessibilityLabel(Text(verbatim: item.name))
          if isSelectingFiles {
            Spacer(minLength: 0)
            fileSelectionIndicator(item, foreground: selectedContent)
          }
        }
        .padding(.horizontal, 12)
        gridMedia(item, foreground: selectedContent)
        BrowserFileMetadata(item: item, display: fileDisplay, foreground: selectedContent)
          .padding(.horizontal, 12)
      }
      .padding(.vertical, 12)
      .frame(maxWidth: .infinity, minHeight: 140, alignment: .topLeading)
      .contentShape(Rectangle())
      .background {
        selectionBackground(for: item, tile: true).clipShape(.rect(cornerRadius: 14))
      }
    }
    return filePrimaryButton(primary, item: item)
      .disabled(isSelectingFiles && !canSelectRow(item))
      .accessibilityAddTraits(selected ? .isSelected : [])
      .accessibilityIdentifier("files.item.\(item.id)")
  }

  private func fileIsSelected(_ item: CloudItem) -> Bool {
    selectedFiles.contains(where: { $0.matches(item) })
  }

  @ViewBuilder private func selectionBackground(for item: CloudItem, tile: Bool = false)
    -> some View
  {
    let selected = isSelectingFiles && fileIsSelected(item)
    if tile && selected {
      theme.selectedTile
    } else {
      let opacity =
        tile && wallpaper != nil && !reduceTransparency
        ? theme.photoTintOpacity(dark: colorScheme == .dark, minimum: 0.42)
        : 1
      theme.surface.opacity(opacity).overlay {
        if selected { theme.accent.opacity(0.15) }
      }
    }
  }

  private func fileCount(_ items: [CloudItem]) -> some View {
    let folders = items.count(where: \.isFolder)
    let folderCount = String(localized: "\(folders) folders")
    let fileCount = String(localized: "\(items.count - folders) files")
    return PreferredSizeNotice(
      text: "\(folderCount), \(fileCount)", identifier: "files.list-count",
      textStyle: .footnote, color: .label
    )
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func canSelectRow(_ item: CloudItem) -> Bool {
    !fileBatchIsRunning && canSelectForMutation(item)
      && (fileIsSelected(item) || selectedFiles.count < OrdinaryBulkMutationPolicy.maximumCount)
  }

  @ViewBuilder private func fileSelectionIndicator(
    _ item: CloudItem, foreground: Color? = nil
  ) -> some View {
    if canSelectForMutation(item) {
      let selected = fileIsSelected(item)
      Image(systemName: selected ? "checkmark.circle.fill" : "circle")
        .font(.title3)
        .foregroundStyle(foreground ?? (selected ? theme.accent : theme.mutedText))
        .accessibilityHidden(true)
    }
  }

  private func selectableFileRow(_ item: CloudItem) -> some View {
    Button {
      toggleSelectedFile(item)
    } label: {
      HStack(spacing: 8) {
        FileRow(
          item: item, thumbnails: store.isUITest ? nil : thumbnails,
          display: fileDisplay, condensed: fileLayout == .condensed
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        fileSelectionIndicator(item)
      }
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!canSelectRow(item))
    .accessibilityAddTraits(fileIsSelected(item) ? .isSelected : [])
    .accessibilityIdentifier("files.item.\(item.id)")
  }

  private func gridMedia(_ item: CloudItem, foreground: Color?) -> some View {
    Color.clear
      .aspectRatio(2, contentMode: .fit)
      .frame(maxWidth: .infinity, maxHeight: 112)
      .overlay {
        GeometryReader { geometry in
          let fallback = Image(systemName: item.isFolder ? "folder.fill" : "doc.fill")
            .font(.system(size: 40))
            .foregroundStyle(foreground ?? (item.isFolder ? theme.folder : theme.fileIcon))
          Group {
            if !store.isUITest && FileThumbnailClient.supports(item) {
              BrowserMediaThumbnail(
                item: item, thumbnails: thumbnails, width: geometry.size.width,
                height: geometry.size.height
              ) { fallback }
            } else {
              fallback
            }
          }
          .frame(width: geometry.size.width, height: geometry.size.height)
        }
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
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
      openFileActions(item)
    } label: {
      Label("Actions", systemImage: "ellipsis.circle")
        .labelStyle(.iconOnly)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .accessibilityLabel(Text("Actions for \(item.name)"))
    .accessibilityIdentifier("files.actions.\(item.id)")
    .raiunAdmitDockLeaf(fixtureID: item.id, control: .actions)
  }

  @ViewBuilder private func fileRowContext<Content: View>(
    _ item: CloudItem, @ViewBuilder content: () -> Content
  ) -> some View {
    if usesFileActionsPanel {
      content()
    } else {
      content().contextMenu { itemActions(item) }
    }
  }

  @ViewBuilder private func filePrimaryButton<Label: View>(
    _ button: Button<Label>, item: CloudItem
  ) -> some View {
    if usesFileActionsPanel && !isSelectingFiles {
      button.buttonStyle(CompactFileActivationStyle { openFileActions(item) })
        .accessibilityInputLabels([Text(verbatim: item.name)])
        .raiunAdmitDockLeaf(fixtureID: item.id, control: .primary)
    } else {
      button.buttonStyle(.plain)
        .raiunAdmitDockLeaf(fixtureID: item.id, control: .primary)
    }
  }

  private func openFileActions(_ item: CloudItem) {
    guard !usesInlineActions, scenePhase == .active else { return }
    if usesFileActionsPanel {
      guard canUseFileActionsPanel else { return }
      searchFocused = false
      toolbarPresentation = nil
    }
    actions.open(item, in: store, active: true)
  }

  private var actionsSheetTarget: Binding<FileActionsTarget?> {
    let presentedID = actions.target?.id
    return Binding(
      get: { usesInlineActions || usesFileActionsPanel ? nil : actions.target },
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
        if usesFileActionsPanel {
          guard actions.consume(presentation.id, in: store, active: canUseFileActionsPanel) else {
            return
          }
        } else {
          actions.select(presentation.id, in: store, active: scenePhase == .active, action: action)
          return
        }
      }
      action()
    }
    if canSelectForMutation(item), !fileBatchIsRunning {
      FileActionButton(
        title: "Select items", systemImage: "checkmark.circle", inline: fullWidth,
        dispatch: dispatch
      ) {
        guard current() else { return }
        startFileSelection(item)
      }
      .accessibilityIdentifier("files.selection.item-start")
    }
    if item.isFolder, !item.isEncryptedBoundary, !store.isUITest, !fileBatchIsRunning {
      FileActionButton(
        title: "Download folder once", systemImage: "folder.badge.plus", inline: fullWidth,
        dispatch: dispatch
      ) {
        guard current(), scenePhase == .active, let sceneID else { return }
        folderOfflineDownload = try? FolderOfflineDownloadAccess(
          item: item, store: store, scene: sceneID)
      }
      .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
      .accessibilityIdentifier("files.download-folder-once")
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
    if !store.isUITest, PermanentLinkCopy.supports(item, space: store.selectedSpace) {
      FileActionButton(
        title: "Permanent link", systemImage: "link", inline: fullWidth, dispatch: dispatch
      ) {
        guard scenePhase == .active, !drawerOpen, current() else { return }
        permanentLink = PermanentLinkCopy(item: item, scene: sceneID, store: store)
      }
      .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
      .accessibilityIdentifier("files.copy-permanent-link")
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
    if !store.isUITest, let space = store.selectedSpace,
      NativeFilePreview.supports(item, in: space), store.folderDestination() != nil
    {
      FileActionButton(
        title: "Preview in Raiun", systemImage: "doc.text.magnifyingglass", inline: fullWidth,
        dispatch: dispatch
      ) {
        if scenePhase == .active { nativePreview = store.serverDocumentAppsTarget(for: item) }
      }
      .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
      .accessibilityIdentifier("files.native-preview")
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
      let location = Self.boundedDetailsLocation(store.breadcrumbs.map(\.name))
      referenceRoute = .details(
        ItemDetailsRequest(
          item: item, location: location,
          fileType: item.listedContentType
            ?? (item.isFolder ? String(localized: "Folder") : String(localized: "File")),
          savedPhoto: SavedPhotoDetailsAccess(item: item, scene: sceneID, store: store)))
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

  private static func boundedDetailsLocation(_ names: [String]) -> String {
    let visible = Array(names.suffix(8))
    let prefix = names.count > visible.count ? ["…"] : []
    let path = (prefix + visible).joined(separator: " / ")
    guard path.count > 256 else { return path }
    return "…/" + String(path.suffix(254))
  }

  @ViewBuilder private var accountMenu: some View {
    if let openAccounts {
      Button(action: openAccounts) {
        BrowserAccountAvatar(accent: selectedAccountAccent)
      }
      .accessibilityLabel("Accounts")
      .accessibilityIdentifier("files.account-menu")
    } else {
      accountSwitcherMenu
    }
  }

  private var accountSwitcherMenu: some View {
    Menu {
      if !store.isUITest, store.selectedAccount != nil {
        Button("Account information", systemImage: "person.text.rectangle") {
          guard scenePhase == .active else { return }
          accountInformation = store.searchContext()
        }
        .disabled(currentToolbarScope == nil)
        .accessibilityIdentifier("files.account-information")
      }
      ForEach(store.accounts) { account in
        Button(account.displayName) { Task { await store.selectAccount(account) } }
      }
      Button("Add account", systemImage: "person.badge.plus") { addAccount = AddAccountRequest() }
    } label: {
      BrowserAccountAvatar(accent: selectedAccountAccent)
    }
    .accessibilityLabel("Accounts")
    .accessibilityIdentifier("files.account-menu")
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

  private func applyFolderRequest() {
    guard let request = nativeFolderRequest, scenePhase == .active, !drawerOpen,
      !fileBatchIsRunning, !isSelectingFiles, store.folderSignInFailure == nil,
      store.folderDestinationIsCurrent(request.destination),
      let scope = currentFilterScope, let toolbar = currentToolbarScope
    else { return }
    searchFocused = false
    searchExpanded = false
    search = ""
    inlineAccountSearch = nil
    toolbarPresentation = nil
    actions.dismiss()
    inlineActions.clear()
    switch request.action {
    case .filter(let type):
      folderFilter = ScopedFolderQuickFilter(scope: scope, selection: FolderQuickFilter(type: type))
    case .duplicates:
      folderFilter = nil
      checksPreferCloud = true
      checksStartWithSearch = false
      fileCheck = toolbar
    case .newNote:
      draftDestination = DraftDestination(folder: request.destination, kind: .openCloudNote)
    }
  }

  private func createDraft(_ kind: NewTextDraftKind) {
    guard scenePhase == .active, let folder = store.folderDestination() else { return }
    draftDestination = DraftDestination(folder: folder, kind: kind)
  }

  private func preview(_ item: CloudItem) {
    if item.name.lowercased().hasSuffix(".raiundraft") {
      guard scenePhase == .active, draftHandoff == nil else { return }
      if let selection = DraftHandoffSelection(item: item, scene: sceneID, store: store) {
        draftHandoff = selection
      } else {
        store.message = String(
          localized:
            "Open this encrypted draft from the top level of Personal on the original account.")
      }
      return
    }
    if !store.isUITest, scenePhase == .active, textEditing == nil,
      MarkdownPreviewBlock.supports(fileName: item.name),
      (try? TextEditorDocument.validateEligibility(for: item)) != nil,
      let session = store.searchContext(), let space = store.selectedSpace
    {
      let target = FileActionsTarget(
        session: session, space: space, folder: store.folder, item: item)
      if target.isCurrent(in: store) {
        markdownReadingID = target.id
        textEditing = target
        return
      }
    }
    guard CloudOCNoteSelection.usesNoteViewer(item) else {
      store.preview(item, canRetry: true)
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

private struct FileBatchDownloadStatus: View {
  @ObservedObject var download: OrdinaryFileBatchDownload
  let scopeID: UUID
  let close: () -> Void

  var body: some View {
    if let report = download.report, report.scopeID == scopeID {
      HStack(spacing: 8) {
        if download.running { ProgressView() }
        VStack(alignment: .leading, spacing: 2) {
          Text("\(report.result.saved) of \(report.result.outcomes.count) saved offline")
          if !download.running, report.result.saved < report.result.outcomes.count {
            Text("The download stopped before every file was saved.")
              .font(.caption)
          }
        }
        Spacer(minLength: 0)
        if download.running {
          Button("Cancel", role: .cancel) { download.cancel(scopeID: scopeID) }
            .frame(minHeight: 44)
        } else {
          Button("Close", action: close).frame(minHeight: 44)
        }
      }
      .padding(.horizontal)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("files.selection.status")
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
  var offlineThumbnail: OfflineImageThumbnailSource? = nil
  var body: some View {
    HStack(spacing: condensed ? 10 : 14) {
      if let offlineThumbnail {
        OfflineImageThumbnail(
          record: offlineThumbnail.record, thumbnails: offlineThumbnail.thumbnails,
          width: condensed ? 24 : 34, height: condensed ? 21 : 26
        ) { glyph }
      } else if let thumbnails, FileThumbnailClient.supports(item) {
        BrowserMediaThumbnail(
          item: item, thumbnails: thumbnails, width: condensed ? 24 : 34,
          height: condensed ? 21 : 26
        ) { glyph }
      } else {
        glyph
      }
      VStack(alignment: .leading, spacing: condensed ? 2 : 4) {
        PreferredSizeNotice(
          text: display?.name(for: item) ?? item.name, identifier: "", reservesTitleWrap: true
        )
        .fixedSize(horizontal: false, vertical: true)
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

struct BrowserFileMetadata: View {
  @Environment(\.raiunTheme) private var theme
  let item: CloudItem
  let display: BrowserFileDisplay?
  var foreground: Color? = nil

  var body: some View {
    Group {
      let fields = [kind, modified].compactMap { $0 }
      if !fields.isEmpty {
        PreferredSizeNotice(
          text: fields.joined(separator: " · "), identifier: "", textStyle: .caption1,
          color: UIColor(foreground ?? theme.mutedText)
        )
        .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var kind: String? {
    if item.isFolder { return String(localized: "Folder") }
    guard let size = item.size else { return String(localized: "File") }
    guard display?.showSize != false else { return nil }
    return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
  }

  private var modified: String? {
    guard display?.showModified == true, let date = item.modifiedAt,
      date.timeIntervalSince1970 > 0
    else { return nil }
    let format: Date.FormatStyle =
      (0..<86_400).contains(Date.now.timeIntervalSince(date))
      ? .dateTime.hour().minute() : .dateTime.year().month().day()
    return date.formatted(format)
  }
}

private struct ItemDetailsView: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  let request: BrowserView.ItemDetailsRequest
  let display: BrowserFileDisplay
  let close: () -> Void
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @State private var photo: SavedPhotoDetailsMetadata?
  private var item: CloudItem { request.item }

  init(
    request: BrowserView.ItemDetailsRequest, display: BrowserFileDisplay,
    close: @escaping () -> Void
  ) {
    self.request = request
    self.display = display
    self.close = close
  }

  var body: some View {
    Form {
      // The browser row would repeat the name and size in a second set of
      // self-sizing labels. Keep a single native field for each detail.
      Section {
        detail("Name", value: item.name)
        detail("Location", value: request.location, identifier: "files.details.location-value")
        detail("File type", value: request.fileType, identifier: "files.details.type-value")
        if display.showSize, let size = item.size {
          detail(
            "Size", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file),
            identifier: "files.details.size-value")
        }
        if display.showModified, let modified = item.modifiedAt {
          detail(
            "Modified", value: modified.formatted(date: .abbreviated, time: .shortened),
            identifier: "files.details.modified-value")
        }
      }
      if scenePhase == .active, let photo,
        request.savedPhoto?.isCurrent(in: store, records: library.offline) == true
      {
        photoSection(photo)
      }
      if !item.isFolder {
        Section {
          Button("Save offline", systemImage: "arrow.down.circle") {
            Task { await store.download(item, scene: sceneID) }
            close()
          }.disabled(store.isUITest)
        }
      }
    }
    .navigationTitle("Details")
    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) } }
    .task(id: request.savedPhoto?.record.id) {
      guard let scope = request.savedPhoto else { return }
      let result = try? await store.readSavedPhotoDetails(scope)
      guard !Task.isCancelled, scenePhase == .active,
        scope.isCurrent(in: store, records: library.offline)
      else { return }
      photo = result
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { photo = nil }
    }
    .onReceive(store.appLock.objectWillChange) { _ in photo = nil }
    .onDisappear { photo = nil }
  }

  private func photoSection(_ metadata: SavedPhotoDetailsMetadata) -> some View {
    Section("Photo details") {
      detail(
        "Image dimensions",
        value: "\(metadata.pixelWidth.formatted()) × \(metadata.pixelHeight.formatted())")
      if let camera = metadata.cameraMake { detail("Camera make", value: camera) }
      if let camera = metadata.cameraModel { detail("Camera model", value: camera) }
      if let date = metadata.cameraDate { detail("Date taken", value: date) }
    }
  }

  @ViewBuilder
  private func detail(
    _ label: LocalizedStringKey, value: String, identifier: String? = nil
  ) -> some View {
    let field = LabeledContent(label) {
      Text(verbatim: value)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text(label))
    .accessibilityValue(Text(verbatim: value))
    if let identifier {
      field.accessibilityIdentifier(identifier)
    } else {
      field
    }
  }
}
