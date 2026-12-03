#if DEBUG
  import Combine
  import Foundation
  import RaiunCore

  // DEV-LIMIT(IOS-016): Fixed paired Debug route; real client/parser, no sockets or saved credentials.
  enum FileVersionsUITestFixture {
    enum Mode: String, Sendable { case populated, empty, unavailable, loading }

    private static var mode: Mode? {
      let arguments = ProcessInfo.processInfo.arguments
      guard arguments.contains("--ui-testing"),
        arguments.filter({ $0 == "--ui-file-versions" }).count == 1,
        let index = arguments.firstIndex(of: "--ui-file-versions"),
        arguments.indices.contains(index + 1)
      else { return nil }
      return Mode(rawValue: arguments[index + 1])
    }

    private static let transport = FileVersionsUITestTransport(mode: mode)

    @MainActor
    static func services(store: AppStore, context: FileVersionsContext) throws
      -> FileVersionsServices?
    {
      guard ProcessInfo.processInfo.arguments.contains("--ui-file-versions") else { return nil }
      guard mode != nil, store.isUITest, store.fileVersionsContextIsCurrent(context),
        context.session.account == UITestFiles.account,
        FileVersionsContext.sameURL(context.session.account.server, UITestFiles.server),
        context.space == UITestFiles.space,
        FileVersionsContext.sameSpace(context.space, UITestFiles.space),
        FileVersionsContext.sameURL(context.folder, UITestFiles.root),
        FileVersionsContext.sameCapturedItem(context.item, UITestFiles.items[2])
      else { throw AccountFileVersionsError.sampleAccount }
      let client = FileVersionsClient(
        account: CloudAccount(
          id: UITestFiles.account.id, server: UITestFiles.server,
          displayName: UITestFiles.account.displayName), transport: transport)
      let item = context.item
      let space = context.space
      return FileVersionsServices(
        context: context,
        current: { store.isUITest && store.fileVersionsContextIsCurrent(context) },
        invalidations: store.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
        list: {
          try Task.checkCancellation()
          guard store.isUITest, store.fileVersionsContextIsCurrent(context) else {
            throw AccountFileVersionsError.unavailable
          }
          let listing = try await store.network {
            try await client.list(
              for: item, in: space, credential: .bearer("RaiunFileVersionsUITestTransport-v1"))
          }
          try Task.checkCancellation()
          guard store.isUITest, store.fileVersionsContextIsCurrent(context),
            context.accepts(listing)
          else { throw AccountFileVersionsError.unavailable }
          return listing
        })
    }
  }

  private actor FileVersionsUITestTransport: HTTPTransport {
    let mode: FileVersionsUITestFixture.Mode?
    private var requests = 0
    private var metadataRequests = 0

    init(mode: FileVersionsUITestFixture.Mode?) { self.mode = mode }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
      try Task.checkCancellation()
      requests += 1
      guard let mode, requests <= 64, maximumResponseBytes > 0,
        request.value(forHTTPHeaderField: "Authorization")
          == "Bearer RaiunFileVersionsUITestTransport-v1",
        request.value(forHTTPHeaderField: "Cache-Control") == "no-store",
        ["Destination", "Overwrite", "If-Match", "If-None-Match", "Range"].allSatisfy({
          request.value(forHTTPHeaderField: $0) == nil
        }), let url = request.url
      else { throw CloudError.invalidEndpoint }
      let server = UITestFiles.server
      let root = UITestFiles.root
      let source = UITestFiles.items[2]
      let collection = server.appendingPathComponent("dav/meta", isDirectory: true)
        .appendingPathComponent(source.id).appendingPathComponent("v", isDirectory: true)
      let response: HTTPResponse
      if FileVersionsContext.sameURL(url, server.appendingPathComponent("graph/v1.0/me/drives")),
        request.httpMethod == "GET"
      {
        let drive: [String: Any] = [
          "id": UITestFiles.space.id, "name": UITestFiles.space.name,
          "root": ["id": UITestFiles.space.rootItemID, "webDavUrl": root.absoluteString],
        ]
        response = HTTPResponse(
          status: 200, body: try JSONSerialization.data(withJSONObject: ["value": [drive]]))
      } else if FileVersionsContext.sameURL(url, root), request.httpMethod == "PROPFIND",
        request.value(forHTTPHeaderField: "Depth") == "1"
      {
        let parent = row(
          root.absoluteString,
          properties:
            "<oc:fileid>root</oc:fileid><d:resourcetype><d:collection/></d:resourcetype>")
        let file = row(
          source.url.absoluteString,
          properties:
            "<oc:fileid>project-plan</oc:fileid><d:resourcetype/><d:getcontentlength>2400000</d:getcontentlength><d:getetag>&quot;fixture-1&quot;</d:getetag>"
        )
        response = report([parent, file])
      } else if FileVersionsContext.sameURL(url, collection), request.httpMethod == "PROPFIND",
        request.value(forHTTPHeaderField: "Depth") == "1", request.httpBody != nil
      {
        metadataRequests += 1
        switch mode {
        case .unavailable: response = HTTPResponse(status: 404, body: Data())
        case .loading:
          try await Task.sleep(for: .seconds(3_600))
          throw CloudError.invalidResponse
        case .empty: response = report([])
        case .populated:
          if metadataRequests > 1 {
            response = report([])
          } else {
            response = report([
              row(
                collection.appendingPathComponent("caf\u{e9}").absoluteString,
                properties:
                  "<d:resourcetype/><d:getlastmodified>Tue, 01 Dec 2026 12:00:00 GMT</d:getlastmodified><d:getcontentlength>0</d:getcontentlength>"
              ),
              row(
                collection.appendingPathComponent("cafe\u{301}").absoluteString,
                properties:
                  "<d:resourcetype/>"),
            ])
          }
        }
      } else {
        throw CloudError.invalidEndpoint
      }
      guard response.body.count <= maximumResponseBytes else { throw CloudError.responseTooLarge }
      try Task.checkCancellation()
      return response
    }

    private func row(_ href: String, properties: String) -> String {
      "<d:response><d:href>\(escape(href))</d:href><d:propstat><d:prop>\(properties)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
    }

    private func report(_ rows: [String]) -> HTTPResponse {
      HTTPResponse(
        status: 207,
        body: Data(
          "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\">\(rows.joined())</d:multistatus>"
            .utf8))
    }

    private func escape(_ value: String) -> String {
      value.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
    }
  }
#endif
