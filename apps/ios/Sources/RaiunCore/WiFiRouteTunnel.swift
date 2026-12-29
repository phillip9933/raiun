#if canImport(Network)
  import Foundation
  import Network

  /// An authenticated single-use loopback listener. HTTPS remains end to end in URLSession.
  actor WiFiRouteTunnel {
    private static let bufferSize = 64 * 1_024
    private static let queue = DispatchQueue(label: "app.raiun.ios.wifi-route")
    private static let loopback = NWEndpoint.Host.ipv4(.loopback)
    private let route: WiFiServerRoute
    private let credential = WiFiRouteProxyCredential()
    private let listener: NWListener
    private let requireAccount: @Sendable () async throws -> Void
    private let requireWiFi: @Sendable () async throws -> Void
    private let prohibitExpensive: Bool
    private let prohibitConstrained: Bool
    private var readiness: AsyncStream<NWListener.State>.Continuation?
    private var clients: [UUID: NWConnection] = [:]
    private var upstream: NWConnection?
    private var connecting: AsyncStream<NWConnection.State>.Continuation?
    private var deadline: Task<Void, Never>?
    private var usedBy: UUID?
    private var closed = false
    private(set) var wasEstablished = false
    var proxyPort: Int? { listener.port.map { Int($0.rawValue) } }

    init(
      route: WiFiServerRoute, request: URLRequest,
      requireAccount: @escaping @Sendable () async throws -> Void,
      requireWiFi: @escaping @Sendable () async throws -> Void
    ) throws {
      self.route = route
      self.requireAccount = requireAccount
      self.requireWiFi = requireWiFi
      prohibitExpensive = !request.allowsExpensiveNetworkAccess
      prohibitConstrained = !request.allowsConstrainedNetworkAccess
      let parameters = NWParameters.tcp
      parameters.requiredLocalEndpoint = .hostPort(host: Self.loopback, port: .any)
      parameters.requiredInterfaceType = .loopback
      listener = try NWListener(using: parameters)
      listener.newConnectionLimit = 4
    }

    func start() async throws -> ProxyConfiguration {
      guard !closed else { throw CancellationError() }
      let (states, continuation) = AsyncStream<NWListener.State>.makeStream()
      readiness = continuation
      listener.stateUpdateHandler = { state in
        continuation.yield(state)
      }
      listener.newConnectionHandler = { [weak self] client in
        guard let self else {
          client.cancel()
          return
        }
        Task { await self.accept(client) }
      }
      deadline = Task { [weak self] in
        do {
          try await Task.sleep(for: .seconds(15))
          await self?.close()
        } catch {}
      }
      listener.start(queue: Self.queue)
      for await state in states {
        try Task.checkCancellation()
        switch state {
        case .ready:
          guard let port = listener.port, port != .any else { throw CloudError.network }
          var proxy = ProxyConfiguration(
            httpCONNECTProxy: .hostPort(host: Self.loopback, port: port), tlsOptions: nil)
          proxy.allowFailover = false
          proxy.applyCredential(username: credential.username, password: credential.password)
          return proxy
        case .failed, .waiting, .cancelled: throw CloudError.network
        case .setup: break
        @unknown default: throw CloudError.network
        }
      }
      try Task.checkCancellation()
      throw CloudError.network
    }

    func close() {
      guard !closed else { return }
      closed = true
      deadline?.cancel()
      readiness?.finish()
      connecting?.finish()
      listener.cancel()
      upstream?.cancel()
      for client in clients.values { client.cancel() }
      clients.removeAll()
    }

    private func accept(_ client: NWConnection) async {
      guard !closed, usedBy == nil,
        case .hostPort(let host, _) = client.endpoint, host == Self.loopback
      else {
        client.cancel()
        return
      }
      let id = UUID()
      clients[id] = client
      client.start(queue: Self.queue)
      defer {
        clients[id] = nil
        client.cancel()
      }
      do {
        switch try await handshake(client) {
        case .authenticate:
          try await Self.send(
            Data(
              ("HTTP/1.1 407 Proxy Authentication Required\r\n"
                + "Proxy-Authenticate: Basic realm=\"Raiun Wi-Fi\"\r\n"
                + "Connection: close\r\nContent-Length: 0\r\n\r\n").utf8), to: client)
        case .accepted:
          guard !closed, usedBy == nil else { return }
          usedBy = id
          for (other, connection) in clients where other != id { connection.cancel() }
          try await requireWiFi()
          try await requireAccount()
          let remote = try await connectToLocalAddress()
          try await requireWiFi()
          try await requireAccount()
          guard !closed else { throw CancellationError() }
          wasEstablished = true
          try await Self.send(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), to: client)
          deadline?.cancel()
          try await relay(client, and: remote)
        case .refused, .incomplete: break
        }
      } catch {
        // The URLSession operation observes stream failure. Errors here can include private IPs.
        if usedBy == id { upstream?.cancel() }
      }
    }

    private func handshake(_ client: NWConnection) async throws -> WiFiRouteConnect.Result {
      var parser = WiFiRouteConnect()
      while !closed {
        let (data, complete) = try await Self.receive(
          client, limit: WiFiRouteConnect.maximumHeaderBytes)
        // TLS starts only after the proxy has authenticated the client and sent the 200 response.
        guard !complete else { return .refused }
        let result = parser.receive(data, authority: route.authority, credential: credential)
        if result != .incomplete { return result }
      }
      throw CancellationError()
    }

    private func connectToLocalAddress() async throws -> NWConnection {
      guard !closed, let address = IPv4Address(route.localAddress),
        let port = NWEndpoint.Port(rawValue: route.port)
      else { throw CloudError.network }
      let parameters = NWParameters.tcp
      parameters.requiredInterfaceType = .wifi
      parameters.prohibitExpensivePaths = prohibitExpensive
      parameters.prohibitConstrainedPaths = prohibitConstrained
      let connection = NWConnection(host: .ipv4(address), port: port, using: parameters)
      upstream = connection
      let (states, continuation) = AsyncStream<NWConnection.State>.makeStream()
      connecting = continuation
      connection.stateUpdateHandler = { state in continuation.yield(state) }
      connection.start(queue: Self.queue)
      defer {
        connecting?.finish()
        connecting = nil
      }
      for await state in states {
        switch state {
        case .ready:
          guard let path = connection.currentPath, Self.isEligiblePath(path) else {
            throw CloudError.network
          }
          connection.pathUpdateHandler = { [weak connection] next in
            if next != path || !Self.isEligiblePath(next) { connection?.cancel() }
          }
          return connection
        case .failed, .waiting, .cancelled: throw CloudError.network
        case .setup, .preparing: break
        @unknown default: throw CloudError.network
        }
      }
      throw CloudError.network
    }

    private static func isEligiblePath(_ path: NWPath) -> Bool {
      path.status == .satisfied && path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.other)
    }

    private func relay(_ client: NWConnection, and remote: NWConnection) async throws {
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { [requireAccount, requireWiFi] in
          try await Self.forward(client, to: remote) {
            try await requireWiFi()
            try await requireAccount()
          }
        }
        group.addTask { [requireAccount] in
          try await Self.forward(remote, to: client, requireAccount: requireAccount)
        }
        let watch = Task { [requireWiFi] in
          do {
            while !Task.isCancelled {
              try await Task.sleep(for: .seconds(2))
              try await requireWiFi()
            }
          } catch {
            guard !Task.isCancelled else { return }
            client.cancel()
            remote.cancel()
          }
        }
        defer { watch.cancel() }
        do {
          while try await group.next() != nil {}
        } catch {
          client.cancel()
          remote.cancel()
          throw error
        }
      }
    }

    private static func forward(
      _ source: NWConnection, to destination: NWConnection,
      requireAccount: @Sendable () async throws -> Void
    ) async throws {
      while true {
        try Task.checkCancellation()
        let (bytes, complete) = try await receive(source, limit: bufferSize)
        try await requireAccount()
        try Task.checkCancellation()
        if !bytes.isEmpty || complete {
          try await send(bytes, to: destination, final: complete)
        }
        if complete { return }
      }
    }

    private static func receive(_ connection: NWConnection, limit: Int) async throws -> (Data, Bool)
    {
      try await withCheckedThrowingContinuation { continuation in
        connection.receive(minimumIncompleteLength: 1, maximumLength: limit) {
          data, _, final, error in
          if let error {
            continuation.resume(throwing: error)
          } else {
            continuation.resume(returning: (data ?? Data(), final))
          }
        }
      }
    }

    private static func send(
      _ data: Data, to connection: NWConnection, final: Bool = false
    ) async throws {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        connection.send(
          content: data.isEmpty ? nil : data,
          contentContext: final ? .finalMessage : .defaultMessage, isComplete: true,
          completion: .contentProcessed { error in
            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
          })
      }
    }
  }
#endif
