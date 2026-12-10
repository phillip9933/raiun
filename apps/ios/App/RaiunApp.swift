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
  // Storm teal roles from Raiun's shared Android redesign. Keep platform text
  // weights, control shapes, and account-specific accents native.
  static let accent = adaptive(light: 0x006A68, dark: 0x77D8D1)
  static let folder = accent
  static let canvas = adaptive(light: 0xF6F8FA, dark: 0x11181C)
  static let surface = adaptive(light: 0xFFFFFF, dark: 0x192327)
  static let mutedText = adaptive(light: 0x52636D, dark: 0xADBEC6)
  static let divider = adaptive(light: 0xDCE3E7, dark: 0x34464E)

  private static func adaptive(light: UInt32, dark: UInt32) -> Color {
    Color(
      uiColor: UIColor { traits in
        let rgb = traits.userInterfaceStyle == .dark ? dark : light
        return UIColor(
          red: CGFloat((rgb >> 16) & 0xFF) / 255,
          green: CGFloat((rgb >> 8) & 0xFF) / 255,
          blue: CGFloat(rgb & 0xFF) / 255,
          alpha: 1)
      })
  }
}

extension View {
  @ViewBuilder
  func opaqueNavigationBarOnModernIOS() -> some View {
    #if compiler(>=6.2)
      if #available(iOS 26, *) {
        scrollEdgeEffectHidden(true, for: .top)
          .toolbarBackground(RaiunTheme.canvas, for: .navigationBar)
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
      Image("RaiunCrest").resizable().scaledToFit().frame(width: 32, height: 32)
        .accessibilityHidden(true)
      Text("Raiun").font(.title2.weight(.semibold))
    }
    .accessibilityElement(children: .combine)
  }
}
