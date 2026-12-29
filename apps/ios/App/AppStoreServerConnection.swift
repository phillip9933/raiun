import Foundation
import RaiunCore
import UIKit

struct ForegroundFileChangeConnection: Sendable {
  let server: URL
  let route: WiFiRouteReadTransport?
  let requireCurrent: @Sendable () async throws -> Void

  func transport(
    _ change: OrdinaryFileChangeTransport.Change, target: URL, in space: CloudSpace
  ) throws -> OrdinaryFileChangeTransport {
    try OrdinaryFileChangeTransport(
      server: server, change: change, target: target, spaceRoot: space.davRoot, route: route,
      requireCurrent: requireCurrent)
  }
}

private struct DirectFileChangeTransport: HTTPTransport {
  let requireCurrent: @MainActor @Sendable () throws -> Void

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    try await requireCurrent()
    return try await URLSessionTransport().send(request, maximumResponseBytes: maximumResponseBytes)
  }
}

extension AppStore {
  var pairedConnectionBlocksFileChanges: Bool {
    browsingWiFiRoute != nil && browsingCertificate != nil
  }

  func browsingTransport(
    _ account: SavedAccount, admission: AppLockController.Admission,
    requireCurrent check: @escaping @MainActor @Sendable () throws -> Void = {}
  ) -> FileBrowsingConnectionTransport {
    let requireCurrent = connectionAdmission(account, admission: admission, requireCurrent: check)
    let route = browsingWiFiRoute
    return FileBrowsingConnectionTransport(
      server: account.server, disallowsCellular: browsingDisallowsCellular,
      certificate: browsingCertificate,
      selectWiFiRoute: { [weak self] in
        guard let self, let route else { return nil }
        try await requireCurrent()
        let name = await self.wifiRouteNetwork.currentName()
        try await requireCurrent()
        guard route.matchesNetworkName(name) else { return nil }
        return await self.admittedWiFiRoute(route) {
          try requireCurrent()
        }
      }, requireCurrent: requireCurrent)
  }

  func setRoutesForegroundFileChanges(
    _ enabled: Bool, context: AccountSearchContext, in scene: AppLockSceneState.ID
  ) {
    guard serverConnectionIsCurrent(context, in: scene), browsingWiFiRoute != nil,
      !enabled || !pairedConnectionBlocksFileChanges,
      routesForegroundFileChanges != enabled
    else { return }
    routesForegroundFileChanges = enabled
  }

  func foregroundFileChangeConnection(
    _ account: SavedAccount, admission: AppLockController.Admission,
    isCurrent: @escaping @MainActor @Sendable () -> Bool
  ) async throws -> ForegroundFileChangeConnection? {
    guard !pairedConnectionBlocksFileChanges else {
      throw WiFiRouteNetwork.SetupError.pairedWritesUnavailable
    }
    guard routesForegroundFileChanges, let route = browsingWiFiRoute else { return nil }
    let pathRevision = wifiRouteNetwork.pathRevision
    let check = connectionAdmission(account, admission: admission) { [weak self] in
      guard let self, self.wifiRouteNetwork.pathRevision == pathRevision,
        UIApplication.shared.applicationState == .active,
        UIApplication.shared.isProtectedDataAvailable, isCurrent()
      else { throw CancellationError() }
    }
    try check()
    let usesLocalAddress = route.matchesNetworkName(await wifiRouteNetwork.currentName())
    try check()
    let requireCurrent: @Sendable () async throws -> Void = { [weak self] in
      try await check()
      guard let self,
        route.matchesNetworkName(await self.wifiRouteNetwork.currentName()) == usesLocalAddress
      else { throw CancellationError() }
      try await check()
    }
    // Bind preflight and submission to this choice, including the usual server route.
    return ForegroundFileChangeConnection(
      server: account.server,
      route: usesLocalAddress ? admittedWiFiRoute(route, requireCurrent: check) : nil,
      requireCurrent: requireCurrent)
  }

  func ordinaryFileChangeClient(
    _ account: SavedAccount, admission: AppLockController.Admission,
    change: OrdinaryFileChangeTransport.Change, target: URL, in space: CloudSpace,
    isCurrent: @escaping @MainActor @Sendable () -> Bool
  ) async throws -> OpenCloudClient {
    let client = makeClient(account)
    guard
      let connection = try await foregroundFileChangeConnection(
        account, admission: admission, isCurrent: isCurrent)
    else {
      // Recheck the ordinary fallback at dispatch, after asynchronous credential lookup.
      // A second scene can pair the route and the identity while an action is open.
      let requireCurrent = connectionAdmission(account, admission: admission) { [weak self] in
        guard let self, isCurrent() else { throw CancellationError() }
        guard !self.pairedConnectionBlocksFileChanges else {
          throw WiFiRouteNetwork.SetupError.pairedWritesUnavailable
        }
      }
      return OpenCloudClient(
        account: client.account,
        transport: DirectFileChangeTransport(requireCurrent: requireCurrent))
    }
    return OpenCloudClient(
      account: client.account,
      transport: try connection.transport(change, target: target, in: space))
  }

  private func connectionAdmission(
    _ account: SavedAccount, admission: AppLockController.Admission,
    requireCurrent check: @escaping @MainActor @Sendable () throws -> Void
  ) -> @MainActor @Sendable () throws -> Void {
    let connectionRevision = browsingConnectionRevision
    let signIn = browserSignInRevision
    return { [weak self] in
      try Task.checkCancellation()
      guard let self, self.appLock.accepts(admission),
        self.selectedAccount == account, self.accounts.contains(account),
        !self.recoveryInProgress, !self.recoveryRequired,
        self.browserSignInRevision == signIn, self.browsingConnectionRevision == connectionRevision
      else { throw CancellationError() }
      try check()
    }
  }

  func enableBrowsingWiFiRoute(
    localAddress: String, context: AccountSearchContext, in scene: AppLockSceneState.ID,
    revision: UUID
  ) async throws {
    let admission = try appLock.captureAdmission()
    try requireServerConnection(context, in: scene, revision: revision, admission: admission)
    guard WiFiServerRoute.isSupportedLocalAddress(localAddress) else {
      throw CloudError.invalidEndpoint
    }
    let connectionRevision = browsingConnectionRevision
    let certificate = browsingCertificate
    wifiRouteNetwork.observe()
    defer { if browsingWiFiRoute == nil { wifiRouteNetwork.stop() } }
    let networkName = try await wifiRouteNetwork.nameForSetup()
    let route = try WiFiServerRoute(
      server: context.account.server, localAddress: localAddress, networkName: networkName)
    let requireCurrent: @MainActor @Sendable () throws -> Void = { [weak self] in
      guard let self, self.browsingConnectionRevision == connectionRevision else {
        throw CancellationError()
      }
      try self.requireServerConnection(context, in: scene, revision: revision, admission: admission)
    }
    try requireCurrent()
    let transport = admittedWiFiRoute(route, requireCurrent: requireCurrent)
    let result: ServerConnectionResult
    if let certificate {
      result = try await certificate.checkOnSelectedWiFi(transport, requireCurrent: requireCurrent)
    } else {
      result = try await ServerConnectionProbe(
        server: context.account.server, transport: transport
      ).check { try await requireCurrent() }
    }
    try requireCurrent()
    guard result == .reachable else {
      if certificate != nil { throw WiFiRouteNetwork.SetupError.pairedReadTestFailed }
      throw WiFiRouteNetwork.SetupError.failedTest
    }
    browsingWiFiRoute = route
  }

  func removeBrowsingWiFiRoute(_ context: AccountSearchContext, in scene: AppLockSceneState.ID) {
    guard serverConnectionIsCurrent(context, in: scene), browsingWiFiRoute != nil else { return }
    browsingWiFiRoute = nil
  }

  private func admittedWiFiRoute(
    _ route: WiFiServerRoute, requireCurrent: @escaping @MainActor @Sendable () throws -> Void
  ) -> WiFiRouteReadTransport {
    WiFiRouteReadTransport(
      route: route,
      requireAccount: {
        try await MainActor.run {
          try requireCurrent()
          guard UIApplication.shared.applicationState == .active else { throw CancellationError() }
        }
      },
      requireWiFi: { [weak self] in
        try await requireCurrent()
        guard let self, route.matchesNetworkName(await self.wifiRouteNetwork.currentName())
        else { throw WiFiRouteNetwork.SetupError.differentNetwork }
        try await requireCurrent()
      })
  }

  func makeBrowsingClient(_ account: SavedAccount, admission: AppLockController.Admission)
    -> OpenCloudClient
  {
    OpenCloudClient(
      account: makeClient(account).account,
      transport: browsingTransport(account, admission: admission))
  }

  func setBrowsingDisallowsCellular(
    _ disallowsCellular: Bool, context: AccountSearchContext, in scene: AppLockSceneState.ID
  ) {
    guard serverConnectionIsCurrent(context, in: scene),
      browsingDisallowsCellular != disallowsCellular
    else { return }
    UserDefaults.standard.set(disallowsCellular, forKey: Self.browsingDisallowsCellularKey)
    browsingDisallowsCellular = disallowsCellular
  }

  func removeBrowsingCertificate(_ context: AccountSearchContext, in scene: AppLockSceneState.ID) {
    guard serverConnectionIsCurrent(context, in: scene), browsingCertificate != nil else { return }
    browsingCertificate = nil
  }

  func installBrowsingCertificate(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID,
    admission: AppLockController.Admission, pkcs12: Data, passphrase: String,
    ticket: ClientCertificateProbeTicket
  ) async throws {
    let connectionRevision = browsingConnectionRevision
    let route = browsingWiFiRoute
    try requireClientCertificateScope(
      context, in: scene, revision: revision, admission: admission, ticket: ticket)
    let load = Task.detached(priority: .utility) {
      try Task.checkCancellation()
      return try FileBrowsingClientCertificate(
        server: context.account.server, pkcs12: pkcs12, passphrase: passphrase)
    }
    let certificate = try await withTaskCancellationHandler {
      try await load.value
    } onCancel: {
      load.cancel()
    }
    let requireCurrent: @MainActor @Sendable () throws -> Void = { [weak self] in
      guard let self, self.browsingConnectionRevision == connectionRevision else {
        throw CancellationError()
      }
      try self.requireClientCertificateScope(
        context, in: scene, revision: revision, admission: admission, ticket: ticket)
    }
    try requireCurrent()
    if let route {
      guard route.matchesNetworkName(await wifiRouteNetwork.currentName()) else {
        throw WiFiRouteNetwork.SetupError.differentNetwork
      }
      try requireCurrent()
      let transport = admittedWiFiRoute(route, requireCurrent: requireCurrent)
      let result = try await certificate.checkOnSelectedWiFi(
        transport, requireCurrent: requireCurrent)
      try requireCurrent()
      guard result == .reachable else { throw WiFiRouteNetwork.SetupError.pairedReadTestFailed }
    }
    browsingCertificate = certificate
  }

  func serverConnectionIsCurrent(_ context: AccountSearchContext, in scene: AppLockSceneState.ID)
    -> Bool
  {
    !isUITest && searchContextIsCurrent(context) && appLock.sceneIsActive(scene)
      && selectedAccount?.id.utf8.elementsEqual(context.account.id.utf8) == true
      && selectedAccount?.server.absoluteString.utf8.elementsEqual(
        context.account.server.absoluteString.utf8) == true
  }

  func testServerConnection(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID
  ) async throws -> ServerConnectionResult {
    let admission = try appLock.captureAdmission()
    return try await ServerConnectionProbe(server: context.account.server).check {
      try await self.requireServerConnection(
        context, in: scene, revision: revision, admission: admission)
    }
  }

  func testServerClientCertificate(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID,
    admission: AppLockController.Admission, pkcs12: Data, passphrase: String,
    ticket: ClientCertificateProbeTicket
  ) async throws -> ClientCertificateProbeResult {
    let probe = try ClientCertificateProbe(server: context.account.server)
    return try await probe.check(
      pkcs12: pkcs12, passphrase: passphrase,
      requireCurrent: {
        try self.requireClientCertificateScope(
          context, in: scene, revision: revision, admission: admission, ticket: ticket)
      }, ticket: ticket)
  }

  private func requireClientCertificateScope(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID,
    admission: AppLockController.Admission, ticket: ClientCertificateProbeTicket
  ) throws {
    try Task.checkCancellation()
    try appLock.require(admission)
    guard ticket.isCurrent, serverConnectionIsCurrent(context, in: scene),
      appLock.ownerSceneRevision(scene) == revision
    else { throw CancellationError() }
  }

  private func requireServerConnection(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID,
    admission: AppLockController.Admission
  ) throws {
    try Task.checkCancellation()
    try appLock.require(admission)
    guard serverConnectionIsCurrent(context, in: scene),
      appLock.activeSceneRevision(scene) == revision
    else { throw CancellationError() }
  }
}
