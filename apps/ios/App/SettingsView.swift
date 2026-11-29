import SwiftUI

struct SettingsView: View {
  @EnvironmentObject private var store: AppStore
  @AppStorage("appearance") private var appearance = "system"
  @State private var addAccount = false
  @State private var pendingRemoval: SavedAccount?
  var body: some View {
    Form {
      SettingsAccountsSection(
        accounts: store.accounts, isSampleAccount: store.isUITest,
        onRemove: { pendingRemoval = $0 }, onAdd: { addAccount = true })
      SettingsAppearanceSection(appearance: $appearance)
      SettingsAboutSection()
    }
    .navigationTitle("Settings").accessibilityIdentifier("screen.settings")
    .sheet(isPresented: $addAccount) { LoginView() }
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
}
