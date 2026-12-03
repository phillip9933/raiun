import Foundation

@testable import RaiunCore

actor SearchFixtureTransport: HTTPTransport {
  private var responses: [HTTPResponse]
  private var requests: [URLRequest] = []
  private var bounds: [Int] = []
  private let cancelAtRequest: Int?

  init(_ responses: [HTTPResponse], cancelAtRequest: Int? = nil) {
    self.responses = responses
    self.cancelAtRequest = cancelAtRequest
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    if requests.count == cancelAtRequest { withUnsafeCurrentTask { $0?.cancel() } }
    guard !responses.isEmpty else { throw CloudError.network }
    return responses.removeFirst()
  }

  func recorded() -> [URLRequest] { requests }
  func recordedBounds() -> [Int] { bounds }
}

enum SearchFixtures {
  static let server = URL(string: "https://cloud.example.test")!
  static let account = CloudAccount(
    id: "synthetic-account", server: server, displayName: "Synthetic")
  static let credential = AccessCredential.bearer("synthetic-search-token")
  static let space = CloudSpace(
    id: "drive-id", name: "Personal",
    davRoot: server.appendingPathComponent("dav/spaces/storage-id"),
    rootItemID: "root-id")
  static let otherSpace = CloudSpace(
    id: "shared-drive", name: "Shared",
    davRoot: server.appendingPathComponent("dav/spaces/shared-storage"),
    rootItemID: "shared-root")
  static var endpoint: URL {
    server.appendingPathComponent("remote.php/dav/spaces", isDirectory: true)
  }

  static func capability(
    _ reports: String = "[\"search-files\"]", meta: String = "{\"statuscode\":100}"
  ) -> HTTPResponse {
    json(
      "{\"ocs\":{\"meta\":\(meta),\"data\":{\"capabilities\":{\"dav\":{\"reports\":\(reports)}}}}}")
  }

  static func spaces(_ values: [CloudSpace] = [space]) -> HTTPResponse {
    let rows: [[String: Any]] = values.map {
      [
        "id": $0.id, "name": $0.name,
        "root": ["id": $0.rootItemID, "webDavUrl": $0.davRoot.absoluteString],
      ]
    }
    return HTTPResponse(
      status: 200, body: try! JSONSerialization.data(withJSONObject: ["value": rows]))
  }

  static func json(_ value: String) -> HTTPResponse {
    HTTPResponse(status: 200, body: Data(value.utf8))
  }

  static func row(
    _ href: String = "/dav/spaces/storage-id/Plan.txt", id: String = "plan-id",
    folder: Bool = false,
    extra: String = "", mime: String = "text/plain", integrity: String = ""
  ) -> String {
    """
    <d:response><d:href>\(href)</d:href><d:propstat><d:prop><oc:fileid>\(id)</oc:fileid><d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype><d:getcontenttype>\(mime)</d:getcontenttype><v:integrity-id>\(integrity)</v:integrity-id>\(extra)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }

  static func document(_ rows: [String]) -> Data {
    Data(
      "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:v=\"ocrclone\">\(rows.joined())</d:multistatus>"
        .utf8)
  }

  static func report(_ rows: [String]) -> HTTPResponse {
    HTTPResponse(status: 207, body: document(rows))
  }

}
