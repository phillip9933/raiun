import SwiftUI

@main
struct RaiunApp: App {
  @UIApplicationDelegateAdaptor(LauncherDelegate.self) private var launcher
  #if DEBUG
    // DEV-LIMIT(IOS-017): Only the exact paired mode selects a private lock fixture.
    @StateObject private var store = AppLockUITestFixture.makeRequestedStore() ?? AppStore()
  #else
    @StateObject private var store = AppStore()
  #endif
  @State private var sceneHosts = AppLockSceneHost.Owner()
  @AppStorage("appearance") private var appearance = "system"

  #if DEBUG
    init() {
      // Each synthetic browser journey starts in the standard layout.
      if ProcessInfo.processInfo.arguments.contains("--ui-testing") {
        UserDefaults.standard.removeObject(forKey: BrowserFileLayout.storageKey)
        #if targetEnvironment(simulator)
          if ProcessInfo.processInfo.arguments.contains("--ui-legacy-home-layout") {
            UserDefaults.standard.set(
              "1|1|quickAccess,recents", forKey: BrowserHomeLayout.storageKey)
          } else {
            UserDefaults.standard.removeObject(forKey: BrowserHomeLayout.storageKey)
          }
          // DEV-LIMIT(IOS-001): Isolate other journeys even if a pin test stops after Save.
          if !ProcessInfo.processInfo.arguments.contains("--ui-keep-pins") {
            UserDefaults.standard.removeObject(forKey: CompactTabOrder.storageKey)
            UserDefaults.standard.removeObject(forKey: CompactTabOrder.legacyStorageKey)
          }
          if ProcessInfo.processInfo.arguments.contains("--ui-fresh-compact-settings") {
            let keys = [
              RaiunChromeSurface.topBar.storageKey, RaiunChromeSurface.dock.storageKey,
              RaiunChromeSurface.menu.storageKey,
            ]
            for key in keys { UserDefaults.standard.removeObject(forKey: key) }
          }
        #endif
      }
    }
  #endif

  var body: some Scene {
    WindowGroup {
      rootContent
        .environmentObject(store)
        .environmentObject(store.library)
        .modifier(RaiunPaletteScope())
        .preferredColorScheme(preferredScheme)
        .onOpenURL { store.resumeOAuth(url: $0) }
    }
    .backgroundTask(.appRefresh(BackupCheckBackgroundRuntime.identifier)) { [store] in
      await store.runScheduledBackgroundBackupCheck()
    }
    .backgroundTask(.appRefresh(SyncRefresh.identifier)) { [store] in
      await store.runSyncRefresh()
    }
  }

  @ViewBuilder private var rootContent: some View {
    #if DEBUG
      if ProjectSpaceCreationUITestFixture.enabled {
        ProjectSpaceCreationUITestFixture()
      } else if TextCopyReviewUITestFixture.enabled {
        TextCopyReviewUITestFixture()
      } else if FileOpeningChoiceUITestFixture.enabled {
        FileOpeningChoiceUITestFixture()
      } else if DocumentEditorUndoUITestFixture.enabled {
        DocumentEditorUndoUITestFixture()
      } else if let mode = AccessibilityProbeView.Mode.requested {
        AccessibilityProbeView(mode: mode)
      } else {
        AppLockRootView(store: store, owner: sceneHosts, preferredScheme: preferredScheme)
          .ignoresSafeArea()
      }
    #else
      AppLockRootView(store: store, owner: sceneHosts, preferredScheme: preferredScheme)
        .ignoresSafeArea()
    #endif
  }

  private var preferredScheme: ColorScheme? {
    #if DEBUG
      // DEV-LIMIT(IOS-001): Explicit UI-test configuration is absent from Release.
      if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--ui-theme"),
        ProcessInfo.processInfo.arguments.indices.contains(index + 1)
      {
        return ProcessInfo.processInfo.arguments[index + 1] == "dark" ? .dark : .light
      }
    #endif
    return appearance == "dark" ? .dark : appearance == "light" ? .light : nil
  }

}

enum RaiunTheme {
  // Fixed Storm colors for the privacy cover and standalone reference views.
  static let accent = RaiunAppPalette.storm.accent
  static let canvas = RaiunAppPalette.storm.canvas
  static let mutedText = RaiunAppPalette.storm.mutedText
}

extension View {
  func opaqueNavigationBarOnModernIOS() -> some View {
    modifier(RaiunOpaqueNavigationBar())
  }
}

private struct RaiunOpaqueNavigationBar: ViewModifier {
  @Environment(\.raiunTheme) private var theme

  func body(content: Content) -> some View {
    #if compiler(>=6.2)
      if #available(iOS 26, *) {
        content.scrollEdgeEffectHidden(true, for: .top)
          .toolbarBackground(theme.canvas, for: .navigationBar)
          .toolbarBackgroundVisibility(.visible, for: .navigationBar)
      } else {
        content
      }
    #else
      content
    #endif
  }
}

struct RaiunBrand: View {
  var body: some View {
    HStack(spacing: 10) {
      Image("RaiunCrest").resizable().scaledToFit().frame(width: 32, height: 32)
        .accessibilityHidden(true)
      Text("Raiun").font(.title2.weight(.semibold))
    }
    .accessibilityElement(children: .combine)
  }
}
