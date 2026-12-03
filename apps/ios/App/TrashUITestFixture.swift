#if DEBUG
  import Combine
  import Foundation
  import RaiunCore

  // DEV-LIMIT(IOS-018): Paired fixed synthetic inventory; no credential lookup or sockets.
  enum TrashUITestFixture {
    enum Mode: String, Sendable { case populated, empty, unsupported, loading, unicode }
    static let longName = "研究資料 — [Quarterly review](notes) & planning records 2026.txt"
    static let longPath = "/Documents/Team research/日本語/Quarterly planning records/" + longName

    @MainActor
    static func services(store: AppStore, context: TrashContext) throws -> TrashServices? {
      let arguments = ProcessInfo.processInfo.arguments
      guard arguments.contains("--ui-testing"),
        let index = arguments.firstIndex(of: "--ui-trash-inventory")
      else { return nil }
      guard store.isUITest, store.trashContextIsCurrent(context),
        context.session.account == UITestFiles.account,
        context.space == UITestFiles.space, arguments.indices.contains(index + 1),
        let mode = Mode(rawValue: arguments[index + 1])
      else { throw AccountTrashError.sampleAccount }
      let client = TrashClient(
        account: CloudAccount(
          id: UITestFiles.account.id, server: UITestFiles.server,
          displayName: UITestFiles.account.displayName),
        transport: TrashUITestTransport(mode: mode))
      let space = context.space
      return TrashServices(
        context: context, current: { store.trashContextIsCurrent(context) },
        invalidations: store.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
        inventory: {
          try Task.checkCancellation()
          guard store.isUITest, store.trashContextIsCurrent(context) else {
            throw AccountTrashError.unavailable
          }
          let listing = try await store.network {
            try await client.inventory(
              in: space, credential: .bearer("RaiunTrashUITestTransport-v1"))
          }
          try Task.checkCancellation()
          guard store.isUITest, store.trashContextIsCurrent(context), context.accepts(listing)
          else {
            throw AccountTrashError.unavailable
          }
          return listing
        })
    }
  }

  private actor TrashUITestTransport: HTTPTransport {
    let mode: TrashUITestFixture.Mode
    private var requests = 0
    private var pending: CheckedContinuation<HTTPResponse, Error>?

    init(mode: TrashUITestFixture.Mode) { self.mode = mode }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
      try Task.checkCancellation()
      guard
        request.value(forHTTPHeaderField: "Authorization") == "Bearer RaiunTrashUITestTransport-v1",
        request.value(forHTTPHeaderField: "Cache-Control") == "no-store",
        request.value(forHTTPHeaderField: "Destination") == nil,
        request.value(forHTTPHeaderField: "Overwrite") == nil
      else { throw CloudError.invalidEndpoint }
      requests += 1
      let response: HTTPResponse
      if requests == 1, request.httpMethod == "GET",
        request.url?.absoluteString == "https://cloud.example.invalid/graph/v1.0/me/drives"
      {
        let space = UITestFiles.space
        let body = try JSONSerialization.data(withJSONObject: [
          "value": [
            [
              "id": space.id, "name": space.name,
              "root": ["id": space.rootItemID, "webDavUrl": space.davRoot.absoluteString],
            ]
          ]
        ])
        response = HTTPResponse(status: 200, body: body)
      } else if requests == 2, request.httpMethod == "PROPFIND",
        request.url?.absoluteString
          == "https://cloud.example.invalid/dav/spaces/trash-bin/personal",
        request.value(forHTTPHeaderField: "Depth") == "1"
      {
        if mode == .loading { return try await waitForCancellation() }
        if mode == .unsupported { return HTTPResponse(status: 404, body: Data()) }
        let rows: String
        switch mode {
        case .empty: rows = ""
        case .unicode:
          rows =
            Self.row("caf%C3%A9", name: "Unicode identity.txt")
            + Self.row("cafe%CC%81", name: "Unicode identity.txt")
        default:
          rows =
            Self.row(
              "report", name: TrashUITestFixture.longName, location: TrashUITestFixture.longPath)
            + Self.row("encrypted", name: "Private.vault")
        }
        response = HTTPResponse(
          status: 207,
          body: Data(
            "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\">\(rows)</d:multistatus>"
              .utf8))
      } else {
        throw CloudError.invalidEndpoint
      }
      guard response.body.count <= maximumResponseBytes else { throw CloudError.responseTooLarge }
      return response
    }

    private func waitForCancellation() async throws -> HTTPResponse {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          pending = continuation
          if Task.isCancelled { cancelPending() }
        }
      } onCancel: {
        Task { await self.cancelPending() }
      }
    }

    private func cancelPending() {
      pending?.resume(throwing: CancellationError())
      pending = nil
    }

    private static func row(_ id: String, name: String, location: String? = nil) -> String {
      let filename = xml(name)
      let path = xml(location ?? "/Documents/\(name)")
      return """
        <d:response><d:href>/dav/spaces/trash-bin/personal/\(id)</d:href><d:propstat><d:prop><d:resourcetype/><oc:trashbin-original-filename>\(filename)</oc:trashbin-original-filename><oc:trashbin-original-location>\(path)</oc:trashbin-original-location></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
    }

    private static func xml(_ value: String) -> String {
      value.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
    }
  }
#endif
