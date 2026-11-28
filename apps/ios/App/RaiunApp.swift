import SwiftUI

@main
struct RaiunApp: App {
    @StateObject private var store = AppStore()
    @AppStorage("appearance") private var appearance = "system"

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .tint(RaiunTheme.accent)
                .preferredColorScheme(preferredScheme)
                .modifier(TestTextSize(enabled: testLargeText))
                .task { await store.restore() }
        }
    }

    private var preferredScheme: ColorScheme? {
        #if DEBUG
        // DEV-LIMIT(IOS-001): Explicit UI-test configuration is absent from Release.
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--ui-theme"),
           ProcessInfo.processInfo.arguments.indices.contains(index + 1) {
            return ProcessInfo.processInfo.arguments[index + 1] == "dark" ? .dark : .light
        }
        #endif
        return appearance == "dark" ? .dark : appearance == "light" ? .light : nil
    }

    private var testLargeText: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--ui-large-text")
        #else
        return false
        #endif
    }
}

private struct TestTextSize: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.dynamicTypeSize(.accessibility2) } else { content }
    }
}

enum RaiunTheme {
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.514, green: 0.820, blue: 0.898, alpha: 1)
            : UIColor(red: 0, green: 0.404, blue: 0.498, alpha: 1)
    })
    static let folder = Color(red: 1, green: 0.706, blue: 0.137)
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
