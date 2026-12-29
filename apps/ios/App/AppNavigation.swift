import RaiunCore
import SwiftUI
import UIKit

struct FolderAddRequest: Identifiable {
  let id = UUID()
  let destination: OrdinaryFolderDestination
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
}

/// Uses a configurable dock on compact screens and the native sidebar on iPad.
struct AppNavigation: View {
  private enum Destination: Hashable {
    case tab(CompactTabDestination)
    case settings, accounts, backups, gallery

    var tab: CompactTabDestination? {
      if case .tab(let tab) = self { return tab }
      return nil
    }
  }

  private struct PersonalRequest: Equatable {
    let id = UUID()
    var opensAdd = false
    var requiresRoot = false
  }

  private struct PersonalLanding: Equatable {
    let request: PersonalRequest
    let scene: UUID
    let presentation: UUID?
    let account: SavedAccount
    let space: CloudSpace
  }

  @EnvironmentObject private var store: AppStore
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.raiunTheme) private var theme
  @Environment(\.layoutDirection) private var layoutDirection
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @ObservedObject private var presentationObservation: AppLockPresentationObservation
  @AppStorage(CompactTabOrder.storageKey) private var compactTabOrder = ""
  @AppStorage(CompactTabOrder.legacyStorageKey) private var legacyTabOrder = ""
  @AppStorage(RaiunChromeSurface.dock.storageKey)
  private var dockAppearance = RaiunSurfaceFinish.opaque.rawValue
  @AppStorage(RaiunChromeSurface.menu.storageKey)
  private var menuAppearance = RaiunSurfaceFinish.opaque.rawValue
  @AppStorage(RaiunChromeSurface.topBar.storageKey)
  private var topBarAppearance = RaiunSurfaceFinish.opaque.rawValue
  @StateObject private var wallpaper = RaiunBackgroundImageStore()
  @State private var selection = Destination.tab(.personal)
  @State private var showsMenu = false
  @GestureState(resetTransaction: Transaction(animation: .easeOut(duration: 0.22)))
  private var drawerDrag: CGFloat = 0
  @State private var settingsPage: SettingsPage?
  @State private var appsContext: AccountSearchContext?
  @State private var shortcutSearch: AccountSearchContext?
  @State private var shortcutDrafts: NewTextDraftAccess?
  @State private var quickNote: QuickNotePresentation?
  @State private var scanShortcutID: UUID?
  @State private var pendingFolderTool: NativeFolderRequest?
  @State private var nativeFolderRequest: NativeFolderRequest?
  @State private var drawerTrash: TrashContext?
  #if RAIUN_VAULT_LINKED
    @State private var drawerVault: EncryptedSpaceBrowser.Presentation?
  #endif
  @State private var clearQuery: UUID?
  @State private var fileChecksRequest: UUID?
  @State private var folderSort = BrowserFolderSort()
  @State private var personalRequest: PersonalRequest? = PersonalRequest()
  @State private var personalRootNeedsRefresh = false
  @State private var folderAddRequest: FolderAddRequest?
  @State private var recentOpenRequest: RecentFileOpenRequest?
  @State private var columnVisibility = NavigationSplitViewVisibility.all
  private let filesRequest: UUID?
  private let admittedScene: @MainActor () -> UUID?
  private let openSavedItem: @MainActor (UUID) -> Void
  private let showSavedItems: @MainActor () -> Void
  private enum SettingsPage { case settings, accounts, backups }
  private var showsSettings: Bool { settingsPage != nil }
  #if DEBUG
    private let referenceContent: AnyView?
    @State private var measuredDockBoundary = RaiunDockRowBoundary.measuring
  #endif

  init(
    filesRequest: UUID?, presentationObservation: AppLockPresentationObservation,
    admittedScene: @escaping @MainActor () -> UUID?,
    openSavedItem: @escaping @MainActor (UUID) -> Void,
    showSavedItems: @escaping @MainActor () -> Void
  ) {
    self.filesRequest = filesRequest
    self.presentationObservation = presentationObservation
    self.admittedScene = admittedScene
    self.openSavedItem = openSavedItem
    self.showSavedItems = showSavedItems
    #if DEBUG
      referenceContent = nil
    #endif
  }

  #if DEBUG
    init<ReferenceContent: View>(@ViewBuilder referenceContent: () -> ReferenceContent) {
      filesRequest = nil
      presentationObservation = AppLockPresentationObservation()
      admittedScene = { nil }
      openSavedItem = { _ in }
      showSavedItems = {}
      self.referenceContent = AnyView(referenceContent())
    }
  #endif

  var body: some View {
    navigation
      .modifier(RaiunWallpaperGeometry())
      .sheet(item: $shortcutDrafts) { access in
        LocalTextDraftsView(access: access, openDraftFolder: showLocatedFile)
      }
      .sheet(item: $quickNote) { note in
        NavigationStack {
          LocalDraftEditor(session: note.session, title: "Quick note") { quickNote = nil }
        }
      }
      .sheet(item: $shortcutSearch) { context in
        SearchView(context: context, includesSavedCopies: true) {
          shortcutSearch = nil
          showLocatedFile()
        }
      }
      .sheet(item: $appsContext, onDismiss: finishFolderTool) { context in
        OpenCloudAppsView(
          context: context, scanShortcutID: scanShortcutID,
          canBindCurrentFolder: selection == .tab(.personal) || selection == .tab(.spaces),
          onWorkflowFolderOpened: {
            showLocatedFile()
            appsContext = nil
          },
          onFolderTool: { request in
            pendingFolderTool = request
            appsContext = nil
          })
      }
      .environmentObject(wallpaper)
      .environment(\.raiunWallpaper, visibleWallpaper)
      .onChange(of: filesRequest) { _, _ in showLocatedFile() }
      .onReceive(SavedShortcutRequest.requests) { request in
        if shortcutReady {
          openShortcut(request)
        } else if scenePhase == .active, store.contentIsReady, !store.loading,
          sceneID.flatMap({ store.appLock.ownerSceneRevision($0) }) != nil
        {
          // A presented editor or another foreground operation must not
          // leave an intent behind that runs when the user dismisses it.
          Task { @MainActor in
            await Task.yield()
            if SavedShortcutRequest.pending() === request, !shortcutReady {
              SavedShortcutRequest.cancel()
            }
          }
        }
      }
      .onChange(of: shortcutReady, initial: true) { _, ready in
        if ready, let request = SavedShortcutRequest.pending() { openShortcut(request) }
      }
      .onChange(of: store.selectedAccount?.id) { _, _ in folderSort = BrowserFolderSort() }
      .onChange(of: store.selectedAccount) { _, _ in
        quickNote = nil
        shortcutDrafts = nil
        shortcutSearch = nil
        scanShortcutID = nil
        pendingFolderTool = nil
        nativeFolderRequest = nil
        closeMenu()
        drawerTrash = nil
        folderAddRequest = nil
        recentOpenRequest = nil
        personalRootNeedsRefresh = false
        if selection == .tab(.personal) { personalRequest = PersonalRequest() }
      }
      .onChange(of: store.browserSignInRevision) { _, _ in
        if selection == .tab(.personal) { personalRequest = PersonalRequest() }
      }
      .onChange(of: scenePhase) { _, phase in
        if phase != .active {
          closeMenu()
          clearDrawerPresentations()
          folderAddRequest = nil
          recentOpenRequest = nil
          cancelAddAfterPersonalLanding()
          wallpaper.revoke()
        }
      }
      .onChange(of: store.contextGeneration) { _, _ in
        clearDrawerPresentations()
        folderAddRequest = nil
        if recentOpenRequest?.isCurrent(in: store, scene: sceneID) == false {
          recentOpenRequest = nil
        }
      }
      .task(id: loadsWallpaper) {
        if loadsWallpaper {
          await wallpaper.load()
        } else {
          wallpaper.revoke()
        }
      }
      .onDisappear { wallpaper.revoke() }
      .task(id: quickOriginOwner) {
        guard quickOriginOwner != nil, let sceneID else { return }
        await store.refreshQuickNotePersonalOrigin(ownerScene: sceneID)
      }
      .task(id: automaticSyncOwner) {
        guard let owner = automaticSyncOwner, let sceneID, let context = store.searchContext()
        else { return }
        await store.watchAutomaticDownloads(context: context, scene: sceneID, epoch: owner.scene)
      }
      .task(id: scheduledBackupOwner) {
        guard let owner = scheduledBackupOwner, let sceneID, let context = store.searchContext()
        else { return }
        await store.watchScheduledBackupChecks(context: context, scene: sceneID, epoch: owner.scene)
      }
      .task(id: personalLanding) {
        guard let landing = personalLanding, !Task.isCancelled else { return }
        if store.selectedSpace?.id != landing.space.id
          || (landing.request.requiresRoot && store.folder != landing.space.davRoot)
        {
          personalRootNeedsRefresh = true
          guard await store.selectSpace(landing.space) else { return }
        } else if personalRootNeedsRefresh, store.breadcrumbs.count == 1 {
          // The Space is selected before its listing completes and can outlive a canceled task.
          guard await store.refreshFolder() else { return }
        }
        guard !Task.isCancelled, personalLanding == landing else { return }
        personalRootNeedsRefresh = false
        personalRequest = nil
        if landing.request.opensAdd, !showsMenu, canOpenMenu {
          _ = routeToCurrentFolderAdd()
        }
      }
  }

  private var regularWidth: Bool {
    UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular
  }

  private var pinned: [CompactTabDestination] {
    CompactTabOrder.destinations(from: compactTabOrder, legacy: legacyTabOrder)
  }

  private var loadsWallpaper: Bool {
    #if DEBUG
      if referenceContent != nil { return false }
      // This opt-in tests the native picker with runner-seeded synthetic media.
      if store.isUITest
        && !ProcessInfo.processInfo.arguments.contains("--ui-background-image-picker-test")
      {
        return false
      }
    #endif
    return scenePhase == .active && store.contentIsReady
      && !store.recoveryRequired && !store.recoveryInProgress
  }

  private var visibleWallpaper: UIImage? {
    guard scenePhase == .active, store.contentIsReady, !store.recoveryRequired,
      !store.recoveryInProgress
    else { return nil }
    if loadsWallpaper, let image = wallpaper.image { return image }
    guard !reduceTransparency, !regularWidth,
      [topBarAppearance, dockAppearance, menuAppearance].contains(where: {
        (RaiunSurfaceFinish(rawValue: $0) ?? .opaque) != .opaque
      })
    else { return nil }
    return UIImage(named: "RaiunLandscape")
  }

  private var canDisplayMenu: Bool {
    scenePhase == .active && store.contentIsReady && !store.recoveryRequired
      && !store.recoveryInProgress && (selection.tab != nil || selection == .gallery)
      && !showsSettings
  }

  private var canOpenMenu: Bool { canDisplayMenu && admittedScene() != nil }

  private var offersEdgeMenuGesture: Bool {
    // SwiftUI can lay out the edge before UIKit has admitted its presentation.
    // Check the live admission when the gesture completes.
    guard canDisplayMenu, !showsMenu, drawerTrash == nil else { return false }
    switch selection {
    case .tab(.personal), .tab(.spaces): return store.breadcrumbs.count <= 1
    default: return true
    }
  }

  private struct AutomaticSyncOwner: Equatable {
    let scene: UUID
    let generation: UUID
    let schedule: UUID
  }

  private var quickOriginOwner: AutomaticSyncOwner? {
    guard !store.loading, case .loaded = store.spaceDiscovery, scenePhase == .active,
      let sceneID, let epoch = store.appLock.ownerSceneRevision(sceneID),
      store.contentIsReady, !store.isUITest
    else { return nil }
    return AutomaticSyncOwner(
      scene: epoch, generation: store.contextGeneration, schedule: store.browserSignInRevision)
  }

  private var automaticSyncOwner: AutomaticSyncOwner? {
    guard scenePhase == .active, let sceneID, admittedScene() != nil,
      let epoch = store.appLock.ownerSceneRevision(sceneID), store.searchContext() != nil
    else { return nil }
    return AutomaticSyncOwner(
      scene: epoch, generation: store.contextGeneration,
      schedule: store.automaticScheduleRevision)
  }

  private var scheduledBackupOwner: AutomaticSyncOwner? {
    guard scenePhase == .active, let sceneID, admittedScene() != nil,
      let epoch = store.appLock.ownerSceneRevision(sceneID), store.searchContext() != nil
    else { return nil }
    return AutomaticSyncOwner(
      scene: epoch, generation: store.contextGeneration, schedule: store.backupCheckScheduleRevision
    )
  }

  private var personalLanding: PersonalLanding? {
    // The live host remains the authority. Its observation only schedules a
    // new render when the native privacy window stops covering the scene.
    guard selection == .tab(.personal), let personalRequest, scenePhase == .active,
      let scene = admittedScene(), store.contentIsReady, !store.recoveryRequired,
      !store.recoveryInProgress, let account = store.selectedAccount
    else { return nil }
    let candidates = store.spaces.filter { $0.isPersonal == true }
    guard candidates.count == 1, let space = candidates.first else { return nil }
    return PersonalLanding(
      request: personalRequest, scene: scene, presentation: presentationObservation.revision,
      account: account, space: space)
  }

  @ViewBuilder private var navigation: some View {
    if regularWidth {
      NavigationSplitView(columnVisibility: $columnVisibility) {
        List(selection: sidebarSelection) {
          ForEach(CompactTabDestination.allCases, id: \.self) { destination in
            NavigationLink(value: Destination.tab(destination)) {
              sidebarLabel(destination.title, systemImage: destination.systemImage)
            }
            .accessibilityIdentifier("navigation.\(destination.rawValue)")
          }
          NavigationLink(value: Destination.backups) {
            sidebarLabel("Backup & sync", systemImage: "externaldrive")
          }
          .accessibilityIdentifier("navigation.backups")
          NavigationLink(value: Destination.gallery) {
            sidebarLabel("Photo gallery", systemImage: "photo.on.rectangle")
          }
          .accessibilityIdentifier("navigation.gallery")
          Button(action: openApps) {
            sidebarLabel("OpenCloud apps", systemImage: "square.grid.2x2")
          }
          .disabled(!canShowApps)
          .accessibilityIdentifier("navigation.apps")
          NavigationLink(value: Destination.accounts) {
            sidebarLabel("Accounts", systemImage: "person.crop.circle")
          }
          .accessibilityIdentifier("navigation.accounts")
          NavigationLink(value: Destination.settings) {
            sidebarLabel("Settings", systemImage: "gearshape")
          }
          .accessibilityIdentifier("navigation.settings")
        }
        .listStyle(.sidebar)
        .navigationTitle("Raiun")
      } detail: {
        destinationView(compact: false)
      }
      .navigationSplitViewStyle(.balanced)
    } else {
      compactNavigation
    }
  }

  private var compactNavigation: some View {
    GeometryReader { viewport in
      if let settingsPage {
        // The AppStore and selected tab outlive this view. Mount only the active
        // screen so a nested UIKit list cannot expose its covered descendants.
        compactSettings(settingsPage)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(theme.canvas)
      } else if let context = drawerTrash {
        TrashView(context: context) {
          if drawerTrash?.id == context.id { drawerTrash = nil }
        }
        .id(context.id)
      } else {
        compactDestinationAndDrawer(width: min(340, viewport.size.width * 0.82))
      }
    }
    .background(theme.canvas.ignoresSafeArea())
    #if RAIUN_VAULT_LINKED
      .sheet(item: $drawerVault) {
        EncryptedSpaceBrowserView(model: store.encryptedSpaceBrowser, presentation: $0)
      }
    #endif
  }

  private func compactDestinationAndDrawer(width: CGFloat) -> some View {
    let direction: CGFloat = layoutDirection == .leftToRight ? 1 : -1
    let menuIsAdmitted = canOpenMenu
    let menuIsOpen = showsMenu && menuIsAdmitted
    let preview = offersEdgeMenuGesture && menuIsAdmitted ? min(width, max(0, drawerDrag)) : 0
    let distance = menuIsOpen ? width + max(-width, min(0, drawerDrag)) : preview
    let progress = width > 0 ? Double(distance / width) : 0
    let destinationAndDrawer = ZStack(alignment: .leading) {
      compactDestinationWithChrome
        .allowsHitTesting(!menuIsOpen)
        .accessibilityHidden(menuIsOpen)
      if menuIsAdmitted && (menuIsOpen || preview > 0) {
        // Mount the drawer for the drag and open state so the closed menu has no controls.
        Button(action: closeMenu) {
          Rectangle().fill(.black.opacity(0.34 * progress)).ignoresSafeArea()
        }
        .buttonStyle(.plain)
        .allowsHitTesting(menuIsOpen)
        .accessibilityHidden(true)
        .transition(.opacity)

        compactDrawerPanel(
          width: width, direction: direction, distance: distance, progress: progress,
          isOpen: menuIsOpen
        )
      }
    }
    return destinationAndDrawer.overlay(alignment: .leading) {
      if offersEdgeMenuGesture {
        Color.clear
          .frame(width: 36)
          .frame(maxHeight: .infinity)
          .contentShape(Rectangle())
          .gesture(drawerGesture(width: width, direction: direction, opening: true))
          .padding(.top, 64)
          .padding(.bottom, 60)
          .accessibilityHidden(true)
      }
    }
  }

  private func compactDrawerPanel(
    width: CGFloat, direction: CGFloat, distance: CGFloat, progress: Double, isOpen: Bool
  ) -> some View {
    let appsAction: (() -> Void)? = canShowApps ? { openApps() } : nil
    let drawer = RaiunCompactDrawer(
      destinations: CompactTabDestination.allCases.filter { !pinned.contains($0) },
      selected: selection.tab,
      finish: RaiunSurfaceFinish(rawValue: menuAppearance) ?? .opaque,
      select: select, openDeletedFiles: drawerTrashAction, openVaults: drawerVaultAction,
      openBackups: { openSettings(.backups) },
      openFileChecks: drawerFileChecksAction,
      openApps: appsAction,
      openGallery: {
        closeMenu()
        folderAddRequest = nil
        recentOpenRequest = nil
        cancelPersonalLanding()
        selection = .gallery
      },
      openSettings: { openSettings(.settings) }, personalStorage: personalStorage,
      isOpen: isOpen, isSliding: drawerDrag != 0,
      mayActivateRow: { showsMenu && canOpenMenu && drawerDrag == 0 },
      dismiss: closeMenu
    )
    return
      drawer
      .frame(width: width)
      .offset(x: reduceMotion ? 0 : direction * (distance - width))
      .opacity(reduceMotion ? progress : 1)
      .simultaneousGesture(
        drawerGesture(width: width, direction: direction, opening: false),
        including: isOpen ? .all : .none
      )
      .allowsHitTesting(isOpen)
      .accessibilityHidden(!isOpen)
      .transition(reduceMotion ? .opacity : .move(edge: .leading))
  }

  private func drawerGesture(width: CGFloat, direction: CGFloat, opening: Bool) -> some Gesture {
    let travelDirection = opening ? direction : -direction
    let threshold = opening ? width / 3 : 56
    return DragGesture(minimumDistance: 8, coordinateSpace: .global)
      .updating($drawerDrag) { value, distance, transaction in
        let travel = travelDirection * value.translation.width
        transaction.animation = nil
        guard canOpenMenu, opening ? offersEdgeMenuGesture : showsMenu,
          travel > abs(value.translation.height)
        else {
          distance = 0
          return
        }
        distance = direction * value.translation.width
      }
      .onEnded { value in
        let travel = travelDirection * value.translation.width
        let predicted = travelDirection * value.predictedEndTranslation.width
        guard canOpenMenu, opening ? offersEdgeMenuGesture : showsMenu,
          travel >= 24, travel > abs(value.translation.height) * 1.25,
          max(travel, predicted) >= threshold
        else { return }
        if opening { openMenu() } else { closeMenu() }
      }
  }

  private var compactDestinationWithChrome: some View {
    VStack(spacing: 0) {
      let page = destinationView(compact: true)
        .environment(\.raiunCompactDrawerIsOpen, showsMenu)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      #if DEBUG
        if probesTranslucentDock {
          page
            .environment(\.raiunDockRowBoundary, measuredDockBoundary)
            .overlay(alignment: .bottom) {
              compactBottomChrome
                .background {
                  Color.clear.contentShape(Rectangle())
                    .onTapGesture {}
                    .accessibilityHidden(true)
                }
                .onGeometryChange(for: CGRect.self) { geometry in
                  geometry.frame(in: .global)
                } action: { frame in
                  measuredDockBoundary =
                    frame.minY.isFinite && frame.height.isFinite && frame.height > 0
                    ? .measured(top: frame.minY, height: frame.height) : .measuring
                }
            }
        } else {
          page
          compactBottomChrome
        }
      #else
        page
        compactBottomChrome
      #endif
    }
  }

  #if DEBUG
    // DEV-LIMIT(IOS-028): the alternate layout is limited to the synthetic Files account.
    private var probesTranslucentDock: Bool {
      guard store.isUITest,
        ProcessInfo.processInfo.arguments.contains("--ui-dock-underlap-test"),
        !reduceTransparency, store.selectedSpace != nil,
        (RaiunSurfaceFinish(rawValue: dockAppearance) ?? .opaque) != .opaque
      else { return false }
      return selection == .tab(.personal) || selection == .tab(.spaces)
    }
  #endif

  private var compactBottomChrome: some View {
    VStack(spacing: 0) {
      if showsCollectionAdd {
        RaiunCompactAddButton(
          title: "Add", identifier: "files.add",
          isEnabled: !store.loading && store.selectedAccount != nil,
          action: openCollectionAdd)
      }
      if showsCompactTransferSummary { activeTransferSummary }
      compactDock
    }
    .fixedSize(horizontal: false, vertical: true)
    .background {
      if !reduceTransparency, let finish = RaiunSurfaceFinish(rawValue: dockAppearance),
        finish != .opaque
      {
        RaiunWallpaperCanvas()
      }
    }
  }

  private var showsCollectionAdd: Bool {
    #if DEBUG
      if referenceContent != nil { return false }
    #endif
    return selection.tab == .favorites || selection.tab == .recents || selection.tab == .offline
  }

  private var showsCompactTransferSummary: Bool {
    #if DEBUG
      if referenceContent != nil { return false }
    #endif
    guard let tab = selection.tab else { return false }
    return tab != .transfers
  }

  private var compactDock: some View {
    RaiunCompactDock(
      destinations: pinned, selected: selection.tab,
      appearance: RaiunSurfaceFinish(rawValue: dockAppearance) ?? .opaque, select: select)
  }

  @ViewBuilder private func compactSettings(_ page: SettingsPage) -> some View {
    #if RAIUN_VAULT_LINKED
      SettingsVaultHost { settingsStack(page) }
    #else
      settingsStack(page)
    #endif
  }

  private func settingsStack(_ page: SettingsPage) -> some View {
    NavigationStack {
      SettingsView(accountsOnly: page == .accounts, backupsOnly: page == .backups).toolbar {
        let close = ToolbarItem(placement: .confirmationAction) {
          Button {
            settingsPage = nil
          } label: {
            Image(systemName: "xmark")
              .font(.body.weight(.semibold))
              .frame(minWidth: 44, minHeight: 44)
              .contentShape(Rectangle())
          }
          .foregroundStyle(Color.primary)
          .tint(Color.primary)
          .accessibilityLabel("Close")
          .accessibilityIdentifier("settings.close")
        }
        #if compiler(>=6.2)
          if #available(iOS 26, *) {
            close.sharedBackgroundVisibility(.hidden)
          } else {
            close
          }
        #else
          close
        #endif
      }
    }
    #if DEBUG
      .environment(\.syntheticCoverCount, presentationObservation.syntheticCoverCount)
    #endif
  }

  private var personalStorage: CloudSpacePresentation? {
    let personal = store.spaces.filter { $0.isPersonal == true }
    return personal.count == 1 ? personal.first?.presentation : nil
  }

  private var sidebarSelection: Binding<Destination?> {
    Binding(
      get: { selection },
      set: { change in
        guard let change else { return }
        switch change {
        case .tab(let destination): select(destination)
        case .settings, .accounts, .backups, .gallery:
          folderAddRequest = nil
          recentOpenRequest = nil
          selection = change
        }
      })
  }

  private func select(_ destination: CompactTabDestination) {
    guard scenePhase == .active, store.contentIsReady,
      !store.recoveryRequired, !store.recoveryInProgress
    else { return }
    closeMenu()
    folderAddRequest = nil
    recentOpenRequest = nil
    selection = .tab(destination)
    switch destination {
    case .personal:
      clearQuery = UUID()
      personalRequest = PersonalRequest()
    case .spaces:
      cancelPersonalLanding()
      clearQuery = UUID()
      if store.selectedSpace != nil {
        store.showSpaceLocations()
      }
    default:
      personalRequest = nil
    }
  }

  private func showLocatedFile() {
    folderAddRequest = nil
    recentOpenRequest = nil
    cancelPersonalLanding()
    clearQuery = UUID()
    selection = .tab(store.selectedSpace?.isPersonal == true ? .personal : .spaces)
  }

  private var shortcutReady: Bool {
    canOpenMenu && !store.loading && store.searchContext() != nil
      && shortcutSearch == nil && shortcutDrafts == nil && quickNote == nil
      && appsContext == nil && !showsMenu && drawerTrash == nil
      && store.message == nil && store.library.message == nil
  }

  private func openShortcut(_ request: SavedShortcutRequest) {
    guard !store.isUITest, shortcutReady,
      drawerTrash == nil, store.message == nil, store.library.message == nil,
      store.searchContext() != nil, (try? store.appLock.captureAdmission()) != nil,
      request.claim()
    else { return }
    switch request.route {
    case .home: select(.personal)
    case .recents: select(.recents)
    case .offline: select(.offline)
    case .newItem:
      guard store.spaces.filter({ $0.isPersonal == true }).count == 1 else { return }
      select(.personal)
      personalRequest = PersonalRequest(opensAdd: true, requiresRoot: true)
    case .savedItems: showSavedItems()
    case .savedItem(let id): openSavedItem(id)
    case .transfers: select(.transfers)
    case .search:
      cancelPersonalLanding()
      shortcutSearch = store.searchContext()
    case .drafts, .quickNote:
      cancelPersonalLanding()
      do {
        let access = try store.openLocalTextDrafts(ownerScene: sceneID)
        if request.route == .drafts {
          shortcutDrafts = access
        } else {
          quickNote = try store.beginQuickNote(access)
        }
      } catch {
        store.message = String(localized: "Open Personal once before starting a quick note.")
      }
    case .scanInbox:
      guard canShowApps else {
        store.message = String(localized: "Connect to your server to scan to Inbox.")
        return
      }
      cancelPersonalLanding()
      scanShortcutID = UUID()
      appsContext = store.searchContext()
    }
  }

  private func cancelPersonalLanding() {
    personalRequest = nil
    personalRootNeedsRefresh = false
  }

  private func openRecentFile(_ request: RecentFileOpenRequest, from source: Destination) {
    guard selection == source, scenePhase == .active, admittedScene() != nil, !showsSettings,
      request.isCurrent(in: store, scene: sceneID)
    else { return }
    showLocatedFile()
    recentOpenRequest = request
  }

  private func consumeRecentOpenRequest(_ id: UUID) -> Bool {
    guard recentOpenRequest?.id == id else { return false }
    recentOpenRequest = nil
    return true
  }

  @ViewBuilder private func destinationView(compact: Bool) -> some View {
    #if DEBUG
      if let referenceContent {
        NavigationStack { referenceDestination(referenceContent) }
      } else {
        appDestination(compact: compact)
      }
    #else
      appDestination(compact: compact)
    #endif
  }

  #if DEBUG
    @ViewBuilder private func referenceDestination(_ content: AnyView) -> some View {
      switch selection {
      case .tab(.personal), .tab(.spaces):
        content
      case .tab(let tab):
        Text(tab.title).font(.body)
      case .backups:
        Text("Backup & sync").font(.body)
      case .gallery:
        Text("Photo gallery").font(.body)
      case .accounts:
        Text("Accounts").font(.body)
      case .settings:
        Text("Settings reference").font(.body)
      }
    }
  #endif

  @ViewBuilder private func appDestination(compact: Bool) -> some View {
    let source = selection
    switch source {
    case .tab(.personal), .tab(.spaces):
      NavigationStack {
        BrowserView(
          showSavedItems: showSavedItems, openNavigationMenu: compact ? openMenu : nil,
          openAccounts: compact ? openAccounts : nil,
          openDeletedFiles: compact ? openDeletedFiles : nil,
          onChooseLocation: cancelPersonalLanding,
          isSpacesTab: source == .tab(.spaces),
          clearQueryRequest: clearQuery, fileChecksRequest: fileChecksRequest,
          nativeFolderRequest: nativeFolderRequest,
          folderAddRequest: folderAddRequest,
          consumeFolderAddRequest: consumeFolderAddRequest, sharedFolderSort: $folderSort,
          recentOpenRequest: recentOpenRequest,
          acceptRecentOpen: { openRecentFile($0, from: source) },
          consumeRecentOpenRequest: consumeRecentOpenRequest
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if !compact { activeTransferSummary }
        }
      }
    case .tab(.offline):
      NavigationStack {
        OfflineView(openDraftFolder: showLocatedFile).toolbar { if compact { menuItem } }
          .modifier(RaiunDestinationBarAppearance(enabled: compact))
      }
    case .tab(.transfers):
      NavigationStack {
        TransfersView(openCurrentFolderAdd: openCurrentFolderAdd)
          .toolbar { if compact { menuItem } }
          .modifier(RaiunDestinationBarAppearance(enabled: compact))
      }
    case .tab(.recents), .tab(.favorites), .tab(.shares):
      if let tab = selection.tab {
        AccountCompactDestinationView(
          destination: tab, onLocated: showLocatedFile,
          onOpenRecent: { openRecentFile($0, from: source) }
        )
        .environment(\.raiunCompactNavigationMenu, compact ? openMenu : nil)
        .id(tab)
      }
    case .backups:
      NavigationStack { SettingsView(backupsOnly: true) }
    case .gallery:
      NavigationStack {
        AccountGalleryView(preferences: store.galleryPreferences, onBrowse: showLocatedFile) {
          openRecentFile($0, from: source)
        }
        .id(ObjectIdentifier(store.galleryPreferences))
        .toolbar { if compact { menuItem } }
        .modifier(RaiunDestinationBarAppearance(enabled: compact))
      }
    case .accounts:
      NavigationStack { SettingsView(accountsOnly: true) }
    case .settings:
      NavigationStack { SettingsView() }
    }
  }

  private var activeTransferSummary: some View {
    ActiveTransferSummary(
      presentationObservation: presentationObservation, admittedScene: admittedScene
    ) { select(.transfers) }
  }

  private func openCurrentFolderAdd() {
    guard selection == .tab(.transfers), canOpenMenu else { return }
    _ = routeToCurrentFolderAdd()
  }

  private func openCollectionAdd() {
    guard showsCollectionAdd, canOpenMenu else { return }
    if !routeToCurrentFolderAdd() {
      select(.personal)
      personalRequest = PersonalRequest(opensAdd: true)
    }
  }

  private func cancelAddAfterPersonalLanding() {
    if personalRequest?.opensAdd == true { personalRequest = PersonalRequest() }
  }

  private func routeToCurrentFolderAdd() -> Bool {
    guard let scene = sceneID,
      let revision = store.appLock.ownerSceneRevision(scene),
      !store.loading, let destination = store.folderDestination(),
      store.folderDestinationIsCurrent(destination)
    else { return false }
    closeMenu()
    personalRequest = nil
    selection = .tab(destination.space.isPersonal == true ? .personal : .spaces)
    folderAddRequest = FolderAddRequest(
      destination: destination, scene: scene, sceneRevision: revision)
    return true
  }

  private func consumeFolderAddRequest(_ id: UUID) {
    guard folderAddRequest?.id == id else { return }
    folderAddRequest = nil
  }

  private func openMenu() {
    guard canOpenMenu else { return }
    recentOpenRequest = nil
    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { showsMenu = true }
  }

  private func closeMenu() {
    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { showsMenu = false }
  }

  private func openSettings(_ page: SettingsPage) {
    guard canOpenMenu else { return }
    withAnimation(nil) { showsMenu = false }
    folderAddRequest = nil
    recentOpenRequest = nil
    cancelAddAfterPersonalLanding()
    settingsPage = page
  }

  private var canShowApps: Bool {
    guard let context = store.searchContext(), let sceneID else { return false }
    return store.serverConnectionIsCurrent(context, in: sceneID)
  }

  private func finishFolderTool() {
    defer { pendingFolderTool = nil }
    guard let request = pendingFolderTool, scenePhase == .active, admittedScene() != nil,
      selection == .tab(.personal) || selection == .tab(.spaces),
      store.folderDestinationIsCurrent(request.destination)
    else { return }
    nativeFolderRequest = request
  }

  private func openApps() {
    guard canShowApps, scenePhase == .active, admittedScene() != nil,
      let context = store.searchContext()
    else { return }
    withAnimation(nil) { showsMenu = false }
    folderAddRequest = nil
    recentOpenRequest = nil
    cancelAddAfterPersonalLanding()
    scanShortcutID = nil
    appsContext = context
  }

  private func openAccounts() {
    openSettings(.accounts)
  }

  private func clearDrawerPresentations() {
    drawerTrash = nil
    #if RAIUN_VAULT_LINKED
      drawerVault = nil
    #endif
  }

  private var drawerFileChecksAction: (() -> Void)? {
    guard selection == .tab(.personal) || selection == .tab(.spaces),
      store.folder != nil, !store.loading, store.folderSignInFailure == nil
    else { return nil }
    return {
      guard canOpenMenu else { return }
      closeMenu()
      fileChecksRequest = UUID()
    }
  }

  private var drawerTrashAction: (() -> Void)? {
    guard store.selectedSpace != nil, !store.loading else { return nil }
    return openDeletedFiles
  }

  private func openDeletedFiles() {
    guard canOpenMenu, drawerTrash == nil, let context = store.trashContext() else { return }
    withAnimation(nil) { showsMenu = false }
    drawerTrash = context
  }

  private var drawerVaultAction: (() -> Void)? {
    #if RAIUN_VAULT_LINKED
      guard !store.isUITest, !store.loading else { return nil }
      return {
        guard canOpenMenu, let sceneID,
          let presentation = store.encryptedSpaceBrowser.start(in: store, ownerScene: sceneID)
        else { return }
        closeMenu()
        drawerVault = presentation
      }
    #else
      return nil
    #endif
  }

  private var menuItem: some ToolbarContent {
    ToolbarItem(placement: .topBarLeading) {
      Button("Menu", systemImage: "line.3.horizontal", action: openMenu)
        .accessibilityIdentifier("navigation.menu")
    }
  }

  private func sidebarLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
    HStack {
      Image(systemName: systemImage).accessibilityHidden(true)
      Text(title).font(.body).fixedSize(horizontal: false, vertical: true)
    }
    .font(.body)
  }
}

private struct RaiunCompactNavigationMenuKey: EnvironmentKey {
  static let defaultValue: (@MainActor () -> Void)? = nil
}

private struct RaiunCompactDrawerIsOpenKey: EnvironmentKey {
  static let defaultValue = false
}

extension EnvironmentValues {
  var raiunCompactNavigationMenu: (@MainActor () -> Void)? {
    get { self[RaiunCompactNavigationMenuKey.self] }
    set { self[RaiunCompactNavigationMenuKey.self] = newValue }
  }

  var raiunCompactDrawerIsOpen: Bool {
    get { self[RaiunCompactDrawerIsOpenKey.self] }
    set { self[RaiunCompactDrawerIsOpenKey.self] = newValue }
  }
}

/// Shows current-account activity without moving transfer controls into Files.
private struct ActiveTransferSummary: View {
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @ObservedObject var presentationObservation: AppLockPresentationObservation

  let admittedScene: @MainActor () -> UUID?
  let openTransfers: @MainActor () -> Void

  private struct Owner: Hashable {
    let scene: UUID
    let accountID: Data
    let transferID: Data
  }

  var body: some View {
    #if DEBUG
      let _ = recordDockTransferProbe()
    #endif
    if scenePhase == .active, let scene = admittedScene(), store.contentIsReady,
      !store.recoveryRequired, !store.recoveryInProgress,
      let accountID = store.selectedAccount?.id
    {
      let active = library.transfers.filter { isActive($0, for: accountID) }
      if let first = active.first {
        let generation = store.contextGeneration
        let owner = Owner(
          scene: scene, accountID: Data(accountID.utf8), transferID: Data(first.id.utf8))
        let detail = active.count == 1 ? activity(first) : ("Transfers in progress", nil)
        ActiveTransferSummaryCard(
          title: detail.0, fraction: detail.1,
          canInteract: {
            guard scenePhase == .active, admittedScene() == scene, store.contentIsReady,
              !store.recoveryRequired, !store.recoveryInProgress,
              store.contextGeneration == generation, let currentAccount = store.selectedAccount,
              currentAccount.id.utf8.elementsEqual(accountID.utf8),
              let current = library.transfers.first(where: { isActive($0, for: accountID) })
            else { return false }
            return current.id.utf8.elementsEqual(first.id.utf8)
          },
          openTransfers: openTransfers
        )
        .id(owner)
      }
    }
  }

  #if DEBUG
    @MainActor private static var lastDockTransferProbe: String?
    @MainActor private static var dockTransferProbeCount = 0

    @MainActor private func recordDockTransferProbe() {
      let arguments = ProcessInfo.processInfo.arguments
      guard arguments.contains("--ui-testing"), arguments.contains("--ui-storm-transfers-test"),
        Self.dockTransferProbeCount < 12
      else { return }
      let hasActive =
        store.selectedAccount.map { account in
          library.transfers.contains { isActive($0, for: account.id) }
        } ?? false
      let probe =
        "active-scene=\(scenePhase == .active) admitted=\(admittedScene() != nil) ready=\(store.contentIsReady) recovery=\(store.recoveryRequired || store.recoveryInProgress) account=\(store.selectedAccount != nil) active-transfer=\(hasActive)"
      guard Self.lastDockTransferProbe != probe else { return }
      Self.lastDockTransferProbe = probe
      Self.dockTransferProbeCount += 1
      NSLog("%@", "RAIUN_UI_DOCK_TRANSFER_FIXTURE_V1 summary \(probe)")
    }
  #endif

  private func isActive(_ entry: TransferEntry, for accountID: String) -> Bool {
    entry.accountID.utf8.elementsEqual(accountID.utf8) && entry.status.isActive
  }

  private func activity(_ entry: TransferEntry) -> (LocalizedStringKey, Double?) {
    switch entry.status {
    case .preparing:
      return ("Preparing upload", fraction(entry.received, of: entry.totalBytes))
    case .uploading:
      if let progress = library.uploadProgress[entry.id] {
        if progress.total > 0, progress.sent >= progress.total {
          return ("Waiting for server confirmation", nil)
        }
        return ("Uploading", fraction(progress.sent, of: progress.total))
      }
      return ("Uploading", nil)
    case .downloading:
      return ("Downloading", fraction(entry.received, of: entry.item.size))
    case .completed, .alreadyPresent, .failed, .cancelled, .interrupted:
      return ("Transfers in progress", nil)
    }
  }

  private func fraction(_ bytes: Int64, of total: Int64?) -> Double? {
    guard let total, total > 0 else { return nil }
    let received = min(max(bytes, 0), total)
    let value = Double(received) / Double(total)
    return received < total ? min(value, Double(1).nextDown) : value
  }
}

private struct ActiveTransferSummaryCard: View {
  @Environment(\.raiunTheme) private var theme
  @State private var expanded = false
  let title: LocalizedStringKey
  let fraction: Double?
  let canInteract: @MainActor () -> Bool
  let openTransfers: @MainActor () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Button {
        guard canInteract() else { return }
        expanded.toggle()
      } label: {
        header
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text(title))
      .accessibilityValue(progressText ?? Text(""))
      .accessibilityHint(expanded ? Text("Hide transfer details") : Text("Show transfer details"))
      .accessibilityIdentifier("files.active-transfer-summary")

      if expanded {
        Divider().padding(.horizontal, 12)
        Button {
          guard canInteract() else { return }
          openTransfers()
        } label: {
          Text("Open Transfers")
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(theme.accent)
        .padding(.horizontal, 12)
        .accessibilityIdentifier("files.open-transfers")
      }
    }
    .background {
      let outline = RoundedRectangle(cornerRadius: 12)
      outline.fill(theme.surface)
        .overlay { outline.strokeBorder(theme.divider) }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    .frame(maxWidth: 460)
    .padding(.horizontal, 12)
    .padding(.vertical, 4)
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 12) {
        Image(systemName: "arrow.up.arrow.down")
          .foregroundStyle(theme.transferAccent)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(title).font(.subheadline.weight(.semibold))
          if let progressText {
            progressText
              .font(.subheadline.monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }
        .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Image(systemName: expanded ? "chevron.up" : "chevron.down")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      if let fraction {
        ProgressView(value: fraction)
          .progressViewStyle(.linear)
          .tint(theme.transferAccent)
          .accessibilityHidden(true)
      }
    }
    .foregroundStyle(.primary)
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .frame(minHeight: 44)
    .contentShape(Rectangle())
  }

  private var progressText: Text? {
    fraction.map {
      Text($0, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
    }
  }
}

#if RAIUN_VAULT_LINKED
  /// Keep the same admitted window when moving between two full-screen
  /// destinations. Only the active navigation stack is mounted.
  private struct SettingsVaultHost<Content: View>: View {
    @EnvironmentObject private var store: AppStore
    @State private var vault: EncryptedSpaceBrowser.Presentation?
    let content: () -> Content

    var body: some View {
      if let current = vault {
        EncryptedSpaceBrowserView(model: store.encryptedSpaceBrowser, presentation: current) {
          if vault?.id == current.id { vault = nil }
        }
        .id(current.id)
      } else {
        content().environment(\.settingsVaultRoute, $vault)
      }
    }
  }
#endif
