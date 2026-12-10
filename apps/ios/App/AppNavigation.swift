import RaiunCore
import SwiftUI
import UIKit

/// Uses a configurable dock on compact screens and the native sidebar on iPad.
struct AppNavigation: View {
  private enum Destination: Hashable {
    case tab(CompactTabDestination)
    case settings

    var tab: CompactTabDestination? {
      if case .tab(let tab) = self { return tab }
      return nil
    }
  }

  private struct PersonalLanding: Equatable {
    let request: UUID
    let scene: UUID
    let account: SavedAccount
    let space: CloudSpace
  }

  @EnvironmentObject private var store: AppStore
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.layoutDirection) private var layoutDirection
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
  @State private var showsSettings = false
  @State private var drawerTrash: TrashContext?
  #if RAIUN_VAULT_LINKED
    @State private var drawerVault: EncryptedSpaceBrowser.Presentation?
  #endif
  @State private var clearQuery: UUID?
  @State private var personalRequest: UUID? = UUID()
  @State private var columnVisibility = NavigationSplitViewVisibility.all
  private let filesRequest: UUID?
  private let admittedScene: @MainActor () -> UUID?
  private let showSavedItems: @MainActor () -> Void
  #if DEBUG
    private let referenceContent: AnyView?
  #endif

  init(
    filesRequest: UUID?, admittedScene: @escaping @MainActor () -> UUID?,
    showSavedItems: @escaping @MainActor () -> Void
  ) {
    self.filesRequest = filesRequest
    self.admittedScene = admittedScene
    self.showSavedItems = showSavedItems
    #if DEBUG
      referenceContent = nil
    #endif
  }

  #if DEBUG
    init<ReferenceContent: View>(@ViewBuilder referenceContent: () -> ReferenceContent) {
      filesRequest = nil
      admittedScene = { nil }
      showSavedItems = {}
      self.referenceContent = AnyView(referenceContent())
    }
  #endif

  var body: some View {
    navigation
      .modifier(RaiunWallpaperGeometry())
      .environmentObject(wallpaper)
      .environment(\.raiunWallpaper, visibleWallpaper)
      .onChange(of: filesRequest) { _, _ in showLocatedFile() }
      .onChange(of: store.selectedAccount) { _, _ in
        closeMenu()
        drawerTrash = nil
        if selection == .tab(.personal) { personalRequest = UUID() }
      }
      .onChange(of: scenePhase) { _, phase in
        if phase != .active {
          closeMenu()
          clearDrawerPresentations()
          wallpaper.revoke()
        }
      }
      .onChange(of: store.contextGeneration) { _, _ in clearDrawerPresentations() }
      .task(id: loadsWallpaper) {
        if loadsWallpaper {
          await wallpaper.load()
        } else {
          wallpaper.revoke()
        }
      }
      .onDisappear { wallpaper.revoke() }
      .task(id: personalLanding) {
        guard let landing = personalLanding, !Task.isCancelled,
          store.selectedSpace?.id != landing.space.id
        else { return }
        await store.selectSpace(landing.space)
        if personalLanding == landing { personalRequest = nil }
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
      if referenceContent != nil || store.isUITest { return false }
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

  private var canOpenMenu: Bool {
    scenePhase == .active && store.contentIsReady && !store.recoveryRequired
      && !store.recoveryInProgress && selection != .settings && !showsSettings
      && admittedScene() != nil
  }

  private var canSwipeOpenMenu: Bool {
    guard canOpenMenu, !showsMenu, drawerTrash == nil else { return false }
    switch selection {
    case .tab(.personal), .tab(.spaces): return store.breadcrumbs.count <= 1
    default: return true
    }
  }

  private var personalLanding: PersonalLanding? {
    guard selection == .tab(.personal), let personalRequest, scenePhase == .active,
      let scene = admittedScene(), store.contentIsReady, !store.recoveryRequired,
      !store.recoveryInProgress, let account = store.selectedAccount
    else { return nil }
    let candidates = store.spaces.filter { $0.isPersonal == true }
    guard candidates.count == 1, let space = candidates.first else { return nil }
    return PersonalLanding(request: personalRequest, scene: scene, account: account, space: space)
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
    GeometryReader { geometry in
      ZStack(alignment: .leading) {
        destinationView(compact: true)
          .environment(\.raiunCompactDrawerIsOpen, showsMenu)
          .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
              if selection == .tab(.personal) || selection == .tab(.spaces) {
                activeTransferSummary
              }
              RaiunCompactDock(
                destinations: pinned, selected: selection.tab,
                appearance: RaiunSurfaceFinish(rawValue: dockAppearance) ?? .opaque, select: select)
            }
          }
          .allowsHitTesting(!showsMenu)
          .accessibilityHidden(showsMenu)
          .simultaneousGesture(
            edgeSwipe(width: geometry.size.width), including: canSwipeOpenMenu ? .all : .none)
        if showsMenu {
          Button(action: closeMenu) {
            Rectangle().fill(.black.opacity(0.34)).ignoresSafeArea()
          }
          .buttonStyle(.plain)
          .accessibilityHidden(true)
          .transition(.opacity)

          RaiunCompactDrawer(
            destinations: CompactTabDestination.allCases.filter { !pinned.contains($0) },
            selected: selection.tab,
            finish: RaiunSurfaceFinish(rawValue: menuAppearance) ?? .opaque,
            select: select, openDeletedFiles: drawerTrashAction, openVaults: drawerVaultAction,
            openSettings: openSettings, personalStorage: personalStorage, dismiss: closeMenu
          )
          .transition(reduceMotion ? .opacity : .move(edge: .leading))
        }
      }
    }
    .sheet(isPresented: $showsSettings) { compactSettings }
    .sheet(item: $drawerTrash) { TrashView(context: $0) }
    #if RAIUN_VAULT_LINKED
      .sheet(item: $drawerVault) {
        EncryptedSpaceBrowserView(model: store.encryptedSpaceBrowser, presentation: $0)
      }
    #endif
  }

  private var compactSettings: some View {
    NavigationStack {
      SettingsView().toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Close") { showsSettings = false }
            .accessibilityIdentifier("settings.close")
        }
      }
    }
  }

  private var personalStorage: CloudSpacePresentation? {
    let personal = store.spaces.filter { $0.isPersonal == true }
    return personal.count == 1 ? personal.first?.presentation : nil
  }

  private func edgeSwipe(width: CGFloat) -> some Gesture {
    DragGesture(minimumDistance: 18).onEnded { value in
      guard canSwipeOpenMenu else { return }
      let fromLeading =
        layoutDirection == .leftToRight
        ? value.startLocation.x : width - value.startLocation.x
      let inward =
        layoutDirection == .leftToRight
        ? value.translation.width : -value.translation.width
      if fromLeading <= 24 && inward >= 56 && inward > abs(value.translation.height) * 1.5 {
        openMenu()
      }
    }
  }

  private var sidebarSelection: Binding<Destination?> {
    Binding(
      get: { selection },
      set: { change in
        guard let change else { return }
        switch change {
        case .tab(let destination): select(destination)
        case .settings: selection = .settings
        }
      })
  }

  private func select(_ destination: CompactTabDestination) {
    guard scenePhase == .active, store.contentIsReady,
      !store.recoveryRequired, !store.recoveryInProgress
    else { return }
    closeMenu()
    selection = .tab(destination)
    switch destination {
    case .personal:
      clearQuery = UUID()
      personalRequest = UUID()
    case .spaces:
      personalRequest = nil
      if store.selectedSpace != nil {
        clearQuery = UUID()
        store.showSpaceLocations()
      }
    default:
      personalRequest = nil
    }
  }

  private func showLocatedFile() {
    personalRequest = nil
    clearQuery = UUID()
    selection = .tab(store.selectedSpace?.isPersonal == true ? .personal : .spaces)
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
      case .settings:
        Text("Settings reference").font(.body)
      }
    }
  #endif

  @ViewBuilder private func appDestination(compact: Bool) -> some View {
    switch selection {
    case .tab(.personal), .tab(.spaces):
      NavigationStack {
        BrowserView(
          showSavedItems: showSavedItems, openNavigationMenu: compact ? openMenu : nil,
          clearQueryRequest: clearQuery
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if !compact { activeTransferSummary }
        }
      }
    case .tab(.offline):
      NavigationStack {
        OfflineView().toolbar { if compact { menuItem } }
          .modifier(RaiunDestinationBarAppearance(enabled: compact))
      }
    case .tab(.transfers):
      NavigationStack {
        TransfersView().toolbar { if compact { menuItem } }
          .modifier(RaiunDestinationBarAppearance(enabled: compact))
      }
    case .tab(.recents), .tab(.favorites), .tab(.shares):
      if let tab = selection.tab {
        AccountCompactDestinationView(destination: tab, onLocated: showLocatedFile)
          .environment(\.raiunCompactNavigationMenu, compact ? openMenu : nil)
          .id(tab)
      }
    case .settings:
      NavigationStack { SettingsView() }
    }
  }

  private var activeTransferSummary: some View {
    ActiveTransferSummary(admittedScene: admittedScene) { select(.transfers) }
  }

  private func openMenu() {
    guard canOpenMenu else { return }
    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { showsMenu = true }
  }

  private func closeMenu() {
    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { showsMenu = false }
  }

  private func openSettings() {
    guard canOpenMenu else { return }
    closeMenu()
    showsSettings = true
  }

  private func clearDrawerPresentations() {
    drawerTrash = nil
    #if RAIUN_VAULT_LINKED
      drawerVault = nil
    #endif
  }

  private var drawerTrashAction: (() -> Void)? {
    guard store.selectedSpace != nil, !store.loading else { return nil }
    return {
      guard canOpenMenu, let context = store.trashContext() else { return }
      closeMenu()
      drawerTrash = context
    }
  }

  private var drawerVaultAction: (() -> Void)? {
    #if RAIUN_VAULT_LINKED
      guard !store.isUITest, !store.loading else { return nil }
      return {
        guard canOpenMenu, let presentation = store.encryptedSpaceBrowser.start(in: store)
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

  let admittedScene: @MainActor () -> UUID?
  let openTransfers: @MainActor () -> Void

  private struct Owner: Hashable {
    let scene: UUID
    let accountID: Data
    let transferID: Data
  }

  var body: some View {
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
    .background(theme.surface, in: RoundedRectangle(cornerRadius: 12))
    .overlay {
      RoundedRectangle(cornerRadius: 12)
        .strokeBorder(theme.divider)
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
