import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var store: AppStore
    @AppStorage("appearance") private var appearance = "system"
    @State private var addAccount = false
    @State private var pendingRemoval: SavedAccount?
    var body: some View {
        Form {
            Section("Accounts") {
                ForEach(store.accounts) { account in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(account.displayName)
                            Text(account.server.host ?? "").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) { pendingRemoval = account } label: {
                            Image(systemName: "person.crop.circle.badge.minus")
                        }.accessibilityLabel("Remove \(account.displayName)")
                            .disabled(store.isUITest)
                    }
                }
                Button("Add account", systemImage: "person.badge.plus") { addAccount = true }
            }
            Section("Appearance") {
                Picker("Theme", selection: $appearance) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }.accessibilityIdentifier("settings.appearance")
            }
            Section("About") {
                LabeledContent("App", value: "Raiun for iOS")
                Text("An independent OpenCloud client.").foregroundStyle(.secondary)
                Link("Source and support", destination: URL(string: "https://github.com/phillip9933/raiun")!)
                Text("Licensed under AGPL-3.0-only.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Settings").accessibilityIdentifier("screen.settings")
        .sheet(isPresented: $addAccount) { LoginView() }
        .confirmationDialog("Remove account from this device?", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            Button("Remove account", role: .destructive) {
                if let account = pendingRemoval { pendingRemoval = nil; Task { await store.removeAccount(account) } }
            }
        } message: { Text("Server files are not deleted. You will need to sign in again to reconnect.") }
    }
}

// DEV-LIMIT(IOS-002): Storage and transfer execution are pending; blocks complete release.
struct OfflineView: View {
    var body: some View {
        ContentUnavailableView("No files saved offline", systemImage: "arrow.down.circle",
                               description: Text("Files saved on this device will appear here."))
            .navigationTitle("Offline").accessibilityIdentifier("screen.offline")
    }
}

struct TransfersView: View {
    var body: some View {
        ContentUnavailableView("No transfers", systemImage: "arrow.up.arrow.down",
                               description: Text("Your uploads and downloads will appear here."))
            .navigationTitle("Transfers").accessibilityIdentifier("screen.transfers")
    }
}
