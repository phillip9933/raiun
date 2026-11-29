import SwiftUI

struct SettingsView: View {
  @EnvironmentObject private var store: AppStore
  @AppStorage("appearance") private var appearance = "system"
  @State private var addAccount = false
  @State private var pendingRemoval: SavedAccount?
  var body: some View {
    Form {
      Section {
        ForEach(store.accounts) { account in
          HStack {
            VStack(alignment: .leading) {
              Text(account.displayName)
              Text(account.server.host ?? "").font(.caption).foregroundStyle(RaiunTheme.mutedText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Server: \(account.server.host ?? "")")
            }
            Spacer()
            Button(role: .destructive) {
              pendingRemoval = account
            } label: {
              Image(systemName: "person.crop.circle.badge.minus")
            }.accessibilityLabel("Remove \(account.displayName)")
              .disabled(store.isUITest)
          }
        }
        Button("Add account", systemImage: "person.badge.plus") { addAccount = true }
      } header: {
        Text("Accounts").foregroundStyle(RaiunTheme.mutedText)
      }
      Section {
        Picker("Theme", selection: $appearance) {
          Text("System").tag("system")
          Text("Light").tag("light")
          Text("Dark").tag("dark")
        }
        .pickerStyle(.inline)
        .accessibilityIdentifier("settings.appearance")
      } header: {
        Text("Appearance").foregroundStyle(RaiunTheme.mutedText)
      }
      Section {
        VStack(alignment: .leading, spacing: 12) {
          LabeledContent("App") {
            Text("Raiun for iOS").foregroundStyle(RaiunTheme.mutedText)
          }
          Text("An independent OpenCloud client.")
            .font(.body).foregroundStyle(RaiunTheme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
          Link(
            "Source and support", destination: URL(string: "https://github.com/phillip9933/raiun")!
          )
          .frame(minHeight: 44, alignment: .leading)
          Text("Licensed under AGPL-3.0-only.")
            .font(.caption).foregroundStyle(RaiunTheme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
        }
      } header: {
        Text("About").foregroundStyle(RaiunTheme.mutedText)
      }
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
