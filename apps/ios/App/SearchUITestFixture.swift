#if DEBUG
  import Foundation
  import RaiunCore

  // DEV-LIMIT(IOS-009): Only paired Debug flags permit in-memory search responses.
  // Real parsers and hydration remain active; there is no network fallback.
  enum SearchUITestFixture {
    static var enabled: Bool {
      let arguments = ProcessInfo.processInfo.arguments
      return arguments.contains("--ui-testing") && arguments.contains("--ui-search-results")
    }

    static func search(_ pattern: String, account: SavedAccount) async throws -> SearchPage {
      let cloud = try admitted(account)
      return try await SearchClient(
        account: cloud, transport: SearchUITestTransport(pattern: pattern)
      )
      .search(pattern: pattern, credential: .bearer(SearchUITestTransport.sentinel))
    }

    static func resolve(_ locator: SearchLocator, account: SavedAccount) async throws
      -> SearchLocation
    {
      let cloud = try admitted(account)
      return try await SearchHydrator(account: cloud, transport: SearchUITestTransport())
        .resolve(locator, credential: .bearer(SearchUITestTransport.sentinel))
    }

    private static func admitted(_ account: SavedAccount) throws -> CloudAccount {
      guard enabled, account == UITestFiles.account else { throw AccountSearchError.sampleAccount }
      return CloudAccount(id: account.id, server: account.server, displayName: account.displayName)
    }
  }

  /// Synthetic responses only. No URLSession, socket, credential lookup or storage.
  private actor SearchUITestTransport: HTTPTransport {
    static let sentinel = "raiun-search-ui-fixture-only"
    private let pattern: String?

    init(pattern: String? = nil) { self.pattern = pattern }

    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      try Task.checkCancellation()
      guard maximumResponseBytes > 0, let url = request.url,
        request.httpBodyStream == nil,
        request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.sentinel)",
        request.value(forHTTPHeaderField: "Cache-Control") == "no-store"
      else { throw CloudError.invalidEndpoint }
      let server = UITestFiles.server
      let body: Data
      let status: Int
      switch (request.httpMethod, url.absoluteString) {
      case (
        "GET",
        server.appendingPathComponent("ocs/v1.php/cloud/capabilities").absoluteString
          + "?format=json"
      ):
        guard request.httpBody == nil else { throw CloudError.invalidResponse }
        body = try JSONSerialization.data(withJSONObject: [
          "ocs": [
            "meta": ["statuscode": 100],
            "data": ["capabilities": ["dav": ["reports": ["search-files"]]]],
          ],
          "synthetic_mode": "RaiunSearchUITestTransport-v1",
        ])
        status = 200
      case ("GET", server.appendingPathComponent("graph/v1.0/me/drives").absoluteString):
        guard request.httpBody == nil else { throw CloudError.invalidResponse }
        let space = UITestFiles.space
        body = try JSONSerialization.data(withJSONObject: [
          "value": [
            [
              "id": space.id, "name": space.name,
              "root": ["id": space.rootItemID, "webDavUrl": space.davRoot.absoluteString],
            ]
          ]
        ])
        status = 200
      case (
        "REPORT",
        server.appendingPathComponent("remote.php/dav/spaces", isDirectory: true).absoluteString
      ):
        guard let pattern, let requestBody = request.httpBody, requestBody.count <= 32_768,
          let xml = String(data: requestBody, encoding: .utf8),
          xml.contains(
            "<oc:pattern>\(Self.escape(pattern.trimmingCharacters(in: .whitespacesAndNewlines)))</oc:pattern>"
          ),
          xml.contains("<oc:limit>51</oc:limit>")
        else { throw CloudError.invalidResponse }
        let query = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = UITestFiles.items.filter { $0.name.localizedStandardContains(query) }
        body = Self.multistatus(matches.map(Self.row))
        status = 207
      case ("PROPFIND", UITestFiles.space.davRoot.absoluteString):
        guard request.value(forHTTPHeaderField: "Depth") == "1",
          let requestBody = request.httpBody, requestBody.count <= 32_768
        else { throw CloudError.invalidResponse }
        let root = UITestFiles.space
        let selfRow = CloudItem(
          id: root.rootItemID, name: root.name, url: root.davRoot, isFolder: true,
          size: nil, modifiedAt: nil, etag: nil)
        body = Self.multistatus(([selfRow] + UITestFiles.items).map(Self.row))
        status = 207
      default:
        throw CloudError.invalidEndpoint
      }
      try Task.checkCancellation()
      guard body.count <= maximumResponseBytes else { throw CloudError.responseTooLarge }
      return HTTPResponse(status: status, body: body)
    }

    private static func multistatus(_ rows: [String]) -> Data {
      Data(
        ("<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:v=\"ocrclone\">"
          + rows.joined() + "</d:multistatus>").utf8)
    }

    private static func row(_ item: CloudItem) -> String {
      let collection = item.isFolder ? "<d:collection/>" : ""
      let size = item.size.map { "<d:getcontentlength>\($0)</d:getcontentlength>" } ?? ""
      let etag = item.etag.map { "<d:getetag>\(escape($0))</d:getetag>" } ?? ""
      return """
        <d:response><d:href>\(escape(item.url.absoluteString))</d:href><d:propstat><d:prop><oc:fileid>\(escape(item.id))</oc:fileid><oc:name>\(escape(item.name))</oc:name><d:resourcetype>\(collection)</d:resourcetype><d:getcontenttype>\(item.isFolder ? "httpd/unix-directory" : "application/octet-stream")</d:getcontenttype><v:integrity-id/>\(size)\(etag)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
    }

    private static func escape(_ value: String) -> String {
      value.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&apos;")
    }
  }
#endif
