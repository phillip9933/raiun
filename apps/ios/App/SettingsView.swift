import SwiftUI
import UIKit

struct SettingsView: View {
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
      SettingsAppearanceSection(appearance: $appearance)
      if let appLockSettingsActions, !store.isUITest {
        AppLockSettingsSection(access: store.appLock, actions: appLockSettingsActions)
      }
      Section {
        NavigationLink {
          FileOpeningSettingsView()
        } label: {
          VStack(alignment: .leading, spacing: 4) {
            Text("Opening files")
            Text("Preview or ask before sharing")
              .font(.caption)
              .foregroundStyle(RaiunTheme.mutedText)
          }
          .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("settings.opening-files-link")
      }
      SettingsAboutSection()
      if let settings = URL(string: UIApplication.openSettingsURLString) {
        Section {
          Link(destination: settings) {
            Text("Language")
              .font(.body)
              .foregroundStyle(.primary)
              .fixedSize(horizontal: false, vertical: true)
              .settingsProbeGeometry("Language label")
          }
          .accessibilityIdentifier("settings.language")
          .settingsProbeGeometry("Language link")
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
    .modifier(SettingsFormBottomScrollEffect(largeText: dynamicTypeSize.isAccessibilitySize))
    .settingsFullProbeGeometry(enabled: recordsSyntheticGeometry)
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

  private var recordsSyntheticGeometry: Bool {
    #if DEBUG
      store.isUITest && ProcessInfo.processInfo.arguments.contains("--ui-testing")
        && store.accounts == [UITestFiles.account]
    #else
      false
    #endif
  }
}

private struct SettingsFormBottomScrollEffect: ViewModifier {
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  let largeText: Bool

  @ViewBuilder
  func body(content: Content) -> some View {
    #if compiler(>=6.2)
      if #available(iOS 26, *), largeText {
        let form = content.scrollEdgeEffectHidden(true, for: .bottom)
        if horizontalSizeClass == .compact {
          // Leave scrollable space for the floating tab bar below the last Settings row.
          form.contentMargins(.bottom, 84, for: .scrollContent)
        } else {
          form
        }
      } else {
        content
      }
    #else
      content
    #endif
  }
}
