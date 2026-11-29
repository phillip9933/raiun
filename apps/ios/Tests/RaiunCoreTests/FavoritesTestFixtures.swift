import Foundation

@testable import RaiunCore

actor FavoritesFixtureTransport: HTTPTransport {
  private var responses: [HTTPResponse]
  private var requests: [URLRequest] = []
  private let cancelAtRequest: Int?
  private let failure: URLError?

  init(_ responses: [HTTPResponse], cancelAtRequest: Int? = nil, failure: URLError? = nil) {
    self.responses = responses
    self.cancelAtRequest = cancelAtRequest
    self.failure = failure
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    if requests.count == cancelAtRequest { withUnsafeCurrentTask { $0?.cancel() } }
    if let failure { throw failure }
    guard !responses.isEmpty else { throw CloudError.network }
    return responses.removeFirst()
  }

  func recorded() -> [URLRequest] { requests }
}

struct FavoritesFixture: Sendable {
  let server = URL(string: "https://cloud.example.test")!
  var account: CloudAccount {
    CloudAccount(id: "account", server: server, displayName: "Synthetic")
  }
  var space: CloudSpace {
    CloudSpace(
      id: "drive", name: "Personal", davRoot: server.appendingPathComponent("dav/spaces/storage"),
      rootItemID: "root")
  }
  var credential: AccessCredential { .bearer("synthetic-token") }

  func item(
    id: String = "storage$id!/folder name", url: URL? = nil, folder: Bool = false,
    encrypted: Bool = false, etag: String? = "\"v1\""
  ) -> CloudItem {
    CloudItem(
      id: id, name: "Plan.txt", url: url ?? space.davRoot.appendingPathComponent("Plan.txt"),
      isFolder: folder, size: 12, modifiedAt: nil, etag: etag, isEncryptedBoundary: encrypted)
  }

  func metadata(for item: CloudItem? = nil, rootID: String = "root") -> [HTTPResponse] {
    let target = item ?? self.item()
    return [
      discovery(rootID: rootID),
      listing([
        row(space.davRoot, id: "root", folder: true),
        row(
          target.url, id: target.id, folder: target.isFolder, encrypted: target.isEncryptedBoundary,
          etag: target.etag ?? ""),
      ]),
    ]
  }

  func discovery(rootID: String = "root") -> HTTPResponse {
    HTTPResponse(
      status: 200,
      body: try! JSONSerialization.data(withJSONObject: [
        "value": [
          [
            "id": space.id, "name": space.name,
            "root": ["id": rootID, "webDavUrl": space.davRoot.absoluteString],
          ]
        ]
      ]))
  }

  func listing(_ rows: [String]) -> HTTPResponse {
    HTTPResponse(
      status: 207,
      body: Data(
        "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:v=\"ocrclone\">\(rows.joined())</d:multistatus>"
          .utf8))
  }

  func row(
    _ url: URL, id: String, folder: Bool = false, encrypted: Bool = false, etag: String = "\"v1\""
  ) -> String {
    """
    <d:response><d:href>\(escaped(url.absoluteString))</d:href><d:propstat><d:prop>
    <oc:fileid>\(escaped(id))</oc:fileid><oc:name>Plan.txt</oc:name>
    <d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
    <d:getcontentlength>12</d:getcontentlength><d:getetag>\(escaped(etag))</d:getetag>
    <d:getcontenttype>\(folder ? "httpd/unix-directory" : "text/plain")</d:getcontenttype>
    <v:integrity-id>\(encrypted ? "encrypted" : "")</v:integrity-id>
    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }

  private func escaped(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
  }
}
