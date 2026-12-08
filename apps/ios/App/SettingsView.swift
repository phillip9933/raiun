import SwiftUI
import UIKit

struct SettingsView: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.appLockSettingsActions) private var appLockSettingsActions
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @AppStorage("appearance") private var appearance = "system"
  @State private var addAccount = false
  @State private var pendingRemoval: SavedAccount?
  @State private var editingAccent: SavedAccount?
  @State private var backupAccount: AccountSearchContext?
  var body: some View {
    Form {
      SettingsAccountsSection(
        accounts: store.accounts, accentOverrides: store.accountAccents,
        isSampleAccount: store.isUITest,
        onEditAccent: { editingAccent = $0 },
        onRemove: { pendingRemoval = $0 }, onAdd: { addAccount = true })
      SettingsAppearanceSection(appearance: $appearance)
      if let appLockSettingsActions, !store.isUITest {
        AppLockSettingsSection(access: store.appLock, actions: appLockSettingsActions)
      }
      SettingsAboutSection()
      if let settings = URL(string: UIApplication.openSettingsURLString) {
        Section {
          Link(destination: settings) {
            Label {
              Text("Language")
                .font(.body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            } icon: {
              Image(systemName: "globe")
                .foregroundStyle(RaiunTheme.accent)
                .accessibilityHidden(true)
            }
          }
          .accessibilityIdentifier("settings.language")
        }
      }
      if !store.isUITest {
        Section {
          Button("Folder backups", systemImage: "externaldrive") {
            backupAccount = store.searchContext()
          }.disabled(store.loading || store.recoveryRequired)
        }
      }
    }
    .settingsFullProbeGeometry(enabled: recordsSyntheticGeometry)
    .navigationTitle("Settings").accessibilityIdentifier("screen.settings")
    .opaqueNavigationBarOnModernIOS()
    .modifier(SettingsTabBarBackground(largeText: dynamicTypeSize.isAccessibilitySize))
    .sheet(isPresented: $addAccount) { LoginView() }
    .sheet(item: $editingAccent) { account in
      AccountAccentView(account: account, choice: store.accountAccents[account.id]) { accent in
        try store.setAccountAccent(accent, for: account)
      }
    }
    .sheet(item: $backupAccount) { session in
      FolderBackupProfilesView(session: session, runs: store.folderBackupRuns)
    }
    .confirmationDialog(
      "Remove account from this device?",
      isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
    ) {
      Button("Remove account", role: .destructive) {
        if let account = pendingRemoval {
          pendingRemoval = nil
          Task { await store.removeAccount(account) }
        }
      }
    } message: {
      Text("Server files are not deleted. You will need to sign in again to reconnect.")
    }
  }

  private var recordsSyntheticGeometry: Bool {
    #if DEBUG
      store.isUITest && ProcessInfo.processInfo.arguments.contains("--ui-testing")
        && store.accounts == [UITestFiles.account]
    #else
      false
    #endif
  }
}

private struct SettingsTabBarBackground: ViewModifier {
  let largeText: Bool

  @ViewBuilder
  func body(content: Content) -> some View {
    #if compiler(>=6.2)
      if #available(iOS 26, *), largeText {
        content
          .scrollEdgeEffectHidden(true, for: .bottom)
          .toolbarBackground(Color(uiColor: .systemBackground), for: .tabBar)
          .toolbarBackgroundVisibility(.visible, for: .tabBar)
      } else {
        content
      }
    #else
      content
    #endif
  }
}
