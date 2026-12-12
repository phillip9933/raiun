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
            Label("Test client certificate", systemImage: "checkmark.shield")
              .fixedSize(horizontal: false, vertical: true)
          }
          .disabled(current == nil)
          .accessibilityIdentifier("server-connection.client-certificate")
          .raiunSettingsRowSurface()
        }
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
