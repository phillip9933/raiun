#if DEBUG
  import SwiftUI

  // DEV-LIMIT(IOS-005): Actual sections, only on the paired synthetic probe route.
  struct SettingsSectionProbe: View {
    let mode: AccessibilityProbeView.Mode
    @State private var appearance = "system"

    var body: some View {
      NavigationStack {
        Form {
          switch mode {
          case .settingsAccounts:
            SettingsAccountsSection(
              accounts: [UITestFiles.account], accentOverrides: [:], isSampleAccount: true,
              onEditAccent: { _ in },
              onRemove: { _ in }, onAdd: {})
          case .settingsAppearance:
            SettingsAppearanceSection(appearance: $appearance)
          case .settingsAbout:
            SettingsAboutSection()
          default:
            EmptyView()
          }
        }
        .navigationTitle("Settings").accessibilityIdentifier("screen.settings")
      }
    }
  }
#endif
