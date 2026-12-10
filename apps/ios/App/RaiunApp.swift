import SwiftUI

@main
struct RaiunApp: App {
  #if DEBUG
    // DEV-LIMIT(IOS-017): Only the exact paired mode selects a private lock fixture.
    @StateObject private var store = AppLockUITestFixture.makeRequestedStore() ?? AppStore()
  #else
    @StateObject private var store = AppStore()
  #endif
  @State private var sceneHosts = AppLockSceneHost.Owner()
  @AppStorage("appearance") private var appearance = "system"

  var body: some Scene {
    WindowGroup {
      rootContent
        .environmentObject(store)
        .environmentObject(store.library)
        .tint(RaiunTheme.accent)
        .preferredColorScheme(preferredScheme)
        .onOpenURL { store.resumeOAuth(url: $0) }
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
  static let accent = Color(
    uiColor: UIColor { traits in
      traits.userInterfaceStyle == .dark
        ? UIColor(red: 0.514, green: 0.820, blue: 0.898, alpha: 1)
        : UIColor(red: 0, green: 0.404, blue: 0.498, alpha: 1)
    })
  static let folder = accent
  static let mutedText = Color(
    uiColor: UIColor { traits in
      traits.userInterfaceStyle == .dark
        ? UIColor(red: 0.678, green: 0.745, blue: 0.776, alpha: 1)
        : UIColor(red: 0.322, green: 0.388, blue: 0.427, alpha: 1)
    })
}

extension View {
  @ViewBuilder
  func opaqueNavigationBarOnModernIOS() -> some View {
    #if compiler(>=6.2)
      if #available(iOS 26, *) {
        scrollEdgeEffectHidden(true, for: .top)
          .toolbarBackground(Color(uiColor: .systemBackground), for: .navigationBar)
          .toolbarBackgroundVisibility(.visible, for: .navigationBar)
      } else {
        self
      }
    #else
      self
    #endif
  }
}

struct RaiunBrand: View {
  var body: some View {
    HStack(spacing: 10) {
      Image("RaiunCrest").resizable().scaledToFit().frame(width: 42, height: 42)
        .accessibilityHidden(true)
      Text("Raiun").font(.largeTitle.weight(.semibold))
    }
    .accessibilityElement(children: .combine)
  }
}
