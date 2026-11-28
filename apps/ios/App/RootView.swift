import SwiftUI

struct RootView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var library: FileLibrary

    var body: some View {
        Group {
            if store.recoveryRequired {
                ContentUnavailableView {
                    Label("Account recovery required", systemImage: "person.crop.circle.badge.exclamationmark")
                } description: {
                    Text("Unlock your device and retry to finish opening or removing saved accounts.")
                } actions: {
                    Button("Retry") { Task { await store.retryRecovery() } }
                        .disabled(store.recoveryInProgress)
                    if store.recoveryInProgress { ProgressView() }
                }
            } else if store.accounts.isEmpty {
                LoginView()
            } else {
                TabView {
                    NavigationStack { BrowserView() }
                        .tabItem { Label("Files", systemImage: "folder") }
                    NavigationStack { OfflineView() }
                        .tabItem { Label("Offline", systemImage: "arrow.down.circle") }
                    NavigationStack { TransfersView() }
                        .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
                    NavigationStack { SettingsView() }
                        .tabItem { Label("Settings", systemImage: "gearshape") }
                }
            }
        }
        .alert("Raiun", isPresented: Binding(get: { store.message != nil || library.message != nil }, set: {
            if !$0 { store.message = nil; library.message = nil }
        })) {
            Button("OK") { store.message = nil; library.message = nil }
        } message: { Text(store.message ?? library.message ?? "") }
    }
}

struct LoginView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        RaiunBrand()
                        Text("Your files. Your cloud.").font(.title3)
                        Text("Connect to your OpenCloud server to browse your files and Spaces.")
                            .foregroundStyle(.secondary)
                    }.padding(.vertical, 16)
                }
                Section("Server") {
                    TextField("https://cloud.example.com", text: $server)
                        .keyboardType(.URL).textContentType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("Server address").accessibilityIdentifier("login.server")
                }
                Section {
                    TextField("Username", text: $username).textContentType(.username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("App password", text: $password).textContentType(.password)
                } header: { Text("App password sign-in") } footer: {
                    Text("Use an app password issued by your server. It is stored in this device’s Keychain.")
                }
                Section {
                    Button {
                        Task {
                            if await store.connect(server: server, username: username, password: password) {
                                password = ""
                                dismiss()
                            }
                        }
                    } label: {
                        HStack {
                            Text("Connect").fontWeight(.semibold)
                            Spacer()
                            if store.loading { ProgressView() } else { Image(systemName: "arrow.right") }
                        }
                    }
                    .disabled(store.loading || server.isEmpty || username.isEmpty || password.isEmpty)
                    .accessibilityIdentifier("login.connect")
                }
            }
            .accessibilityIdentifier("login.screen")
            .navigationTitle("Welcome")
            .interactiveDismissDisabled(store.loading)
            .onDisappear { password = "" }
        }
    }
}
