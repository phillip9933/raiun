import RaiunCore
import SwiftUI
import UIKit

struct LoginView: View {
  @Environment(\.raiunTheme) private var theme
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @State private var server = ""
  @State private var username = ""
  @State private var password = ""
  @State private var clientID = ""
  @State private var useAppPassword = false
  @State private var usePrivateBrowser = false
  @State private var discovery = OIDCDiscovery()
  @State private var presenter: UIViewController?
  @State private var signInTask: Task<Void, Never>?
  private let showsCancel: Bool
  private let reauthorizing: SavedAccount?

  init(
    initialServer: URL? = nil, prefersAppPassword: Bool = false, showsCancel: Bool = false,
    reauthorizing: SavedAccount? = nil
  ) {
    _server = State(initialValue: (reauthorizing?.server ?? initialServer)?.absoluteString ?? "")
    _useAppPassword = State(initialValue: reauthorizing == nil && prefersAppPassword)
    self.showsCancel = showsCancel
    self.reauthorizing = reauthorizing
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          VStack(alignment: .leading, spacing: 8) {
            RaiunBrand()
            Text("Connect to your OpenCloud server to browse your files and Spaces.")
              .foregroundStyle(theme.mutedText)
          }.padding(.vertical, 8)
            .listRowBackground(theme.surface)
        }
        Section("Server address") {
          TextField("https://cloud.example.com", text: $server)
            .keyboardType(.URL).textContentType(.URL)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .accessibilityLabel("Server address").accessibilityIdentifier("login.server")
            .disabled(store.loading || reauthorizing != nil)
            .listRowBackground(theme.surface)
        }
        Section {
          if reauthorizing == nil {
            Toggle("Use an app password", isOn: $useAppPassword).disabled(store.loading)
          }
          if useAppPassword && reauthorizing == nil {
            LabeledContent("Username") {
              TextField("Username", text: $username).textContentType(.username)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .multilineTextAlignment(.trailing)
            }
            LabeledContent("App password") {
              SecureField("App password", text: $password).textContentType(.password)
                .multilineTextAlignment(.trailing)
            }
          } else if reauthorizing == nil {
            DisclosureGroup("Administrator settings") {
              TextField("Registered iOS client ID (optional)", text: $clientID)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityLabel("Registered iOS client ID")
              Text(
                "Raiun can register automatically when your server supports it. Enter an iOS client ID if your administrator provided one."
              )
              .font(.caption).foregroundStyle(.secondary)
            }
          }
          if !useAppPassword {
            Toggle("Use a private sign-in window", isOn: $usePrivateBrowser)
              .accessibilityIdentifier("login.private-browser")
          }
        } footer: {
          Text(
            useAppPassword
              ? "Create an app password in OpenCloud on the web under your account’s security settings. Raiun keeps it in this device’s Keychain."
              : "Sign in securely through your server’s browser page. Raiun stores the session in this device’s Keychain."
          )
        }
        .listRowBackground(theme.surface)
        .disabled(store.loading)
        Section {
          Button(action: connect) {
            HStack {
              (useAppPassword ? Text("Connect") : Text("Sign in with browser")).fontWeight(
                .semibold)
              Spacer()
              if store.loading { ProgressView() } else { Image(systemName: "arrow.right") }
            }
          }
          .disabled(
            store.loading || server.isEmpty
              || (useAppPassword
                ? username.isEmpty || password.isEmpty : presenter == nil)
          )
          .accessibilityIdentifier("login.connect")
          .listRowBackground(theme.surface)
          if store.loading {
            Button("Cancel sign-in", role: .cancel) {
              signInTask?.cancel()
              store.oauthCoordinator.cancel()
            }
          }
        }
      }
      .scrollContentBackground(.hidden)
      .background(theme.canvas)
      .navigationTitle(Text(reauthorizing == nil ? LocalizedStringKey("Welcome") : "Sign in again"))
      .navigationBarTitleDisplayMode(.inline)
      .opaqueNavigationBarOnModernIOS()
      .toolbar {
        if showsCancel {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { dismiss() }
              .disabled(store.loading)
              .accessibilityIdentifier("login.cancel")
          }
        }
      }
      .background(SignInPresentationAnchor { presenter = $0 }.frame(width: 0, height: 0))
      .interactiveDismissDisabled(store.loading)
      .onDisappear {
        signInTask?.cancel()
        password = ""
      }
    }
  }

  private func connect() {
    let prefersPrivateBrowser = usePrivateBrowser
    signInTask = Task {
      let connected: Bool
      if useAppPassword {
        connected = await store.connect(server: server, username: username, password: password)
      } else if let presenter {
        let configuredID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        connected = await store.connectWithBrowser(
          server: server,
          administratorClientID: configuredID.isEmpty ? nil : configuredID, presenting: presenter,
          prefersPrivateBrowser: prefersPrivateBrowser, discovery: discovery,
          reauthorizing: reauthorizing)
      } else {
        return
      }
      if connected {
        password = ""
        dismiss()
      }
    }
  }
}

/// The browser belongs to this login window, including on multi-window iPadOS.
private struct SignInPresentationAnchor: UIViewControllerRepresentable {
  let ready: (UIViewController) -> Void
  func makeUIViewController(context: Context) -> Controller { Controller(ready: ready) }
  func updateUIViewController(_ controller: Controller, context: Context) {}

  final class Controller: UIViewController {
    let ready: (UIViewController) -> Void
    init(ready: @escaping (UIViewController) -> Void) {
      self.ready = ready
      super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { return nil }
    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      ready(self)
    }
  }
}
