import SwiftUI
import UIKit

struct SettingsView: View {
  @Environment(\.raiunTheme) private var theme
  @EnvironmentObject private var store: AppStore
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.appLockSettingsActions) private var appLockSettingsActions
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
      Section("Personalization") {
        NavigationLink {
          SettingsAppearanceView(appearance: $appearance)
        } label: {
          entry("Appearance", detail: "Theme, language and file list", icon: "paintpalette")
        }
        .accessibilityIdentifier("settings.appearance-link")
        NavigationLink {
          FileOpeningSettingsView()
        } label: {
          entry("Opening files", detail: "Preview or ask before sharing", icon: "folder")
        }
        .accessibilityIdentifier("settings.opening-files-link")
      }
      if let appLockSettingsActions, !store.isUITest {
        AppLockSettingsSection(access: store.appLock, actions: appLockSettingsActions)
      }
      if !store.isUITest {
        Section("Data") {
          Button("Folder backups", systemImage: "externaldrive") {
            backupAccount = store.searchContext()
          }.disabled(store.loading || store.recoveryRequired)
        }
      }
      SettingsAboutSection()
    }
    .scrollContentBackground(.hidden)
    .background { RaiunMenuBackground() }
    .modifier(SettingsFormBottomScrollEffect(largeText: dynamicTypeSize.isAccessibilitySize))
    .settingsFullProbeGeometry(enabled: store.recordsSyntheticSettingsGeometry)
    .navigationTitle("Settings").accessibilityIdentifier("screen.settings")
    .opaqueNavigationBarOnModernIOS()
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

  private func entry(
    _ title: LocalizedStringKey, detail: LocalizedStringKey, icon: String
  ) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: icon).frame(width: 24).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(title)
        Text(detail).font(.caption).foregroundStyle(theme.mutedText)
      }
      .fixedSize(horizontal: false, vertical: true)
    }
  }

}

private struct SettingsFormBottomScrollEffect: ViewModifier {
  let largeText: Bool

  @ViewBuilder
  func body(content: Content) -> some View {
    #if compiler(>=6.2)
      if #available(iOS 26, *), largeText {
        content.scrollEdgeEffectHidden(true, for: .bottom)
      } else {
        content
      }
    #else
      content
    #endif
  }
}
