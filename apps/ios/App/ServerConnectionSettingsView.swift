import Network
import RaiunCore
import SwiftUI

struct ServerConnectionSettingsView: View {
  let context: AccountSearchContext
  @Environment(\.raiunTheme) private var theme
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var visible = false
  @State private var pending: Request?
  @State private var completed: Completed?
  @State private var showsCertificateTest = false
  @State private var network: NetworkKind?
  @State private var localAddress = ""
  @State private var routeRequest: RouteRequest?
  @State private var routeFailure: LocalizedStringKey?

  private enum NetworkKind: Sendable {
    case wifi, cellular, other, unavailable

    init(_ path: NWPath) {
      if path.status != .satisfied {
        self = .unavailable
      } else if path.usesInterfaceType(.wifi) {
        self = .wifi
      } else if path.usesInterfaceType(.cellular) {
        self = .cellular
      } else {
        self = .other
      }
    }

    var title: LocalizedStringKey {
      switch self {
      case .wifi: "Wi-Fi"
      case .cellular: "Cellular"
      case .other: "Other network"
      case .unavailable: "No connection"
      }
    }
  }

  private struct Scope: Equatable {
    let contextID: UUID
    let scene: AppLockSceneState.ID
    let revision: UUID
  }

  private struct Request: Equatable {
    let scope: Scope
    let id = UUID()
  }

  private struct Completed {
    let request: Request
    let result: ServerConnectionResult
  }

  private struct RouteRequest: Equatable {
    let scope: Scope
    let address: String
    let id = UUID()
  }

  private var scope: Scope? {
    guard visible, scenePhase == .active, let sceneID,
      store.serverConnectionIsCurrent(context, in: sceneID),
      let revision = store.appLock.activeSceneRevision(sceneID)
    else { return nil }
    return Scope(contextID: context.id, scene: sceneID, revision: revision)
  }

  var body: some View {
    let current = scope
    Form {
      if current != nil || (store.isUITest && store.searchContextIsCurrent(context)) {
        Section("Server") {
          Text(verbatim: context.account.server.absoluteString)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("server-connection.server")
        }
        .raiunSettingsRowSurface()
        Section {
          if let network, current != nil {
            LabeledContent("Current network") { Text(network.title) }
              .accessibilityIdentifier("server-connection.network")
          }
          Text("Raiun uses the system network connection and verifies HTTPS certificates.")
        }
        .fixedSize(horizontal: false, vertical: true)
        .raiunSettingsRowSurface()
        wiFiRouteSection(current)
        Section {
          Toggle(
            "Use cellular for cloud file reads",
            isOn: Binding(
              get: { !store.browsingDisallowsCellular },
              set: { allowsCellular in
                guard let current = scope else { return }
                store.setBrowsingDisallowsCellular(
                  !allowsCellular, context: context, in: current.scene)
              })
          )
          .disabled(current == nil)
          .accessibilityIdentifier("server-connection.cellular-browsing")
        } footer: {
          Text(
            """
            Applies to listings, search, file previews, server thumbnails and offline downloads \
            for all accounts. Other requests use their usual connection settings.
            """
          )
          .fixedSize(horizontal: false, vertical: true)
        }
        .raiunSettingsRowSurface()
        Section {
          Button("Test HTTPS connection") {
            guard let current = scope else { return }
            completed = nil
            pending = Request(scope: current)
          }
          .disabled(current == nil || (pending != nil && completed?.request != pending))
          .accessibilityIdentifier("server-connection.test")
          if let pending, pending.scope == current {
            if let completed, completed.request == pending {
              resultLabel(completed.result)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("server-connection.result")
            } else {
              ProgressView("Testing HTTPS connection…")
            }
          }
        } footer: {
          Text("Checks server reachability without signing in.")
        }
        .raiunSettingsRowSurface()
        Section {
          Button {
            guard scope != nil else { return }
            showsCertificateTest = true
          } label: {
            Label("Client certificate", systemImage: "checkmark.shield")
              .fixedSize(horizontal: false, vertical: true)
          }
          .disabled(current == nil)
          .accessibilityIdentifier("server-connection.client-certificate")
          if let current, store.browsingCertificate != nil {
            Text("A client certificate is enabled for cloud file reads.")
              .fixedSize(horizontal: false, vertical: true)
            Button("Remove client certificate", role: .destructive) {
              store.removeBrowsingCertificate(context, in: current.scene)
            }
            .accessibilityIdentifier("server-connection.remove-client-certificate")
          }
        }
        .raiunSettingsRowSurface()
      } else {
        Text("Server connection is unavailable.")
          .raiunSettingsRowSurface()
      }
    }
    .privacySensitive()
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .tint(theme.accent)
    .navigationTitle("Wi-Fi & certificates")
    .navigationBarTitleDisplayMode(.inline)
    .accessibilityIdentifier("screen.server-connection")
    .opaqueNavigationBarOnModernIOS()
    .navigationDestination(isPresented: $showsCertificateTest) {
      ServerClientCertificateTestView(context: context)
    }
    .onAppear { visible = true }
    .onDisappear {
      visible = false
      routeRequest = nil
      routeFailure = nil
      localAddress = ""
      reset()
    }
    .onChange(of: current) { _, next in
      network = nil
      if pending?.scope != next { reset() }
    }
    .task(id: current) {
      guard let current else { return }
      // Show the interface type only. No SSID, location or network probe.
      let monitor = NWPathMonitor()
      let (updates, continuation) = AsyncStream<NetworkKind>.makeStream(
        bufferingPolicy: .bufferingNewest(1))
      monitor.pathUpdateHandler = { path in
        continuation.yield(NetworkKind(path))
      }
      monitor.start(queue: DispatchQueue(label: "app.raiun.ios.connection-status"))
      defer { monitor.cancel() }
      for await update in updates {
        guard !Task.isCancelled, current == scope else { return }
        network = update
      }
    }
    .task(id: pending) {
      guard let pending, pending.scope == scope else { return }
      do {
        let result = try await store.testServerConnection(
          context, in: pending.scope.scene, revision: pending.scope.revision)
        guard !Task.isCancelled, self.pending == pending, scope == pending.scope else { return }
        completed = Completed(request: pending, result: result)
      } catch {
        guard !Task.isCancelled, self.pending == pending, scope == pending.scope else { return }
        reset()
      }
    }
    .task(id: routeRequest) {
      guard let routeRequest else { return }
      defer {
        if self.routeRequest == routeRequest { self.routeRequest = nil }
      }
      guard routeRequest.scope == scope else { return }
      do {
        try await store.enableBrowsingWiFiRoute(
          localAddress: routeRequest.address, context: context, in: routeRequest.scope.scene,
          revision: routeRequest.scope.revision)
        localAddress = ""
      } catch {
        guard !Task.isCancelled, self.routeRequest == routeRequest else { return }
        switch error {
        case WiFiRouteNetwork.SetupError.permissionRequested:
          routeFailure = "Allow Precise Location, then select Test and enable again."
        case WiFiRouteNetwork.SetupError.permission:
          routeFailure = "Allow Precise Location in iOS Settings, then try again."
        case WiFiRouteNetwork.SetupError.unavailable, WiFiRouteNetwork.SetupError.differentNetwork:
          routeFailure = "Join the Wi-Fi network you want to use, then try again."
        case WiFiRouteNetwork.SetupError.pairedReadTestFailed:
          routeFailure = "Could not verify the client certificate on the local HTTPS connection."
        case CloudError.invalidEndpoint:
          routeFailure = "Enter a private IPv4 address for the same HTTPS server."
        case is CancellationError:
          break
        default:
          routeFailure =
            "Could not verify the local HTTPS connection. Check the address and Local Network access."
        }
      }
    }
  }

  private func wiFiRouteSection(_ current: Scope?) -> some View {
    Section {
      if let route = store.browsingWiFiRoute {
        LabeledContent("Selected Wi-Fi", value: route.networkName)
        LabeledContent("Local IPv4 address", value: route.localAddress)
        Text(
          "If the Wi-Fi name changes or is unavailable, new requests use the usual server address."
        )
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
        Toggle(
          "Use local address for file changes",
          isOn: Binding(
            get: { store.routesForegroundFileChanges },
            set: { enabled in
              guard let current = scope else { return }
              store.setRoutesForegroundFileChanges(enabled, context: context, in: current.scene)
            })
        )
        .disabled(
          current == nil || routeRequest != nil
            || (store.pairedConnectionBlocksFileChanges && !store.routesForegroundFileChanges)
        )
        .accessibilityIdentifier("server-connection.wifi-file-changes")
        Text(
          store.pairedConnectionBlocksFileChanges
            ? "File changes are unavailable while both the local Wi-Fi address and the client certificate are enabled."
            : "Includes uploads from the Files picker, folder creation, rename, copy, move and deletion of individual files."
        )
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
        Button("Remove Wi-Fi route", role: .destructive) {
          guard let current = scope else { return }
          store.removeBrowsingWiFiRoute(context, in: current.scene)
        }
        .disabled(current == nil)
        .accessibilityIdentifier("server-connection.wifi-remove")
      } else {
        TextField("Local IPv4 address", text: $localAddress)
          .textContentType(.URL)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .disabled(current == nil || routeRequest != nil)
          .accessibilityIdentifier("server-connection.wifi-address")
        Button("Test and enable on current Wi-Fi") {
          guard let current = scope else { return }
          routeFailure = nil
          routeRequest = RouteRequest(
            scope: current, address: localAddress.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        .disabled(current == nil || localAddress.isEmpty || routeRequest != nil)
        .accessibilityIdentifier("server-connection.wifi-enable")
        if routeRequest != nil { ProgressView("Testing Wi-Fi route…") }
        if let routeFailure {
          Text(routeFailure)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("server-connection.wifi-result")
        }
      }
    } header: {
      Text("Local address on Wi-Fi")
    } footer: {
      Text(
        """
        Uses the local address for cloud file reads on this Wi-Fi during this sign-in. Use the same \
        HTTPS name, port and server path on both networks.
        """
      )
      .fixedSize(horizontal: false, vertical: true)
    }
    .raiunSettingsRowSurface()
  }

  @ViewBuilder
  private func resultLabel(_ result: ServerConnectionResult) -> some View {
    switch result {
    case .reachable: Text("Server responded successfully.")
    case .responded(let statusCode): Text("The HTTPS server returned status \(statusCode).")
    case .failed: Text("Could not verify the HTTPS connection.")
    }
  }

  private func reset() {
    pending = nil
    completed = nil
  }
}
