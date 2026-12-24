import Foundation

extension EncryptedRootCreationClient {
  struct RootObservation {
    let id: String
    let etag: String
    let proof: String?
  }

  func verifyServer(_ credential: AccessCredential, _ requireCurrent: Admission) async throws {
    var url = URLComponents(
      url: account.server.appendingPathComponent("ocs/v1.php/cloud/capabilities"),
      resolvingAgainstBaseURL: false)
    url?.queryItems = [URLQueryItem(name: "format", value: "json")]
    guard let url = url?.url else { throw CloudError.invalidEndpoint }
    var request = try self.request(url, method: "GET", credential: credential, allowQuery: true)
    request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let response = try await send(request, status: 200, limit: 1_024 * 1_024, requireCurrent)
    guard let result = try? JSONDecoder().decode(ServerCapabilities.self, from: response.body),
      result.ocs.meta.statuscode == 100 && result.ocs.meta.status == "ok",
      result.ocs.data.version.product == "OpenCloud"
    else { throw EncryptedRootCreationError.unsupportedServer }
  }

  func spaceRequest(name: String, credential: AccessCredential) throws -> URLRequest {
    var url = URLComponents(
      url: account.server.appendingPathComponent("graph/v1.0/drives"),
      resolvingAgainstBaseURL: false)
    url?.queryItems = [URLQueryItem(name: "template", value: "none")]
    guard let url = url?.url else { throw CloudError.invalidEndpoint }
    var request = try self.request(url, method: "POST", credential: credential, allowQuery: true)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    request.httpBody = try JSONSerialization.data(withJSONObject: [
      "name": name, "@libre.graph.contentType": "application/vnd.opencloud.vault",
    ])
    return request
  }

  func spaceAcknowledgement(_ data: Data, expectedName: String) throws -> String {
    guard let drive = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let id = drive["id"] as? String, SpaceMembersParser.validText(id, maximum: 4_096),
      let name = drive["name"] as? String, name.utf8.elementsEqual(expectedName.utf8),
      drive["driveType"] as? String == "project",
      drive["@libre.graph.contentType"] as? String == "application/vnd.opencloud.vault",
      let root = drive["root"] as? [String: Any], root["deleted"] == nil,
      let rootID = root["id"] as? String, rootID.utf8.elementsEqual(id.utf8),
      let rawURL = root["webDavUrl"] as? String, rawURL.utf8.count <= 16_384,
      let url = URL(string: rawURL), url.absoluteString.utf8.elementsEqual(rawURL.utf8),
      url.cloudPathSegments.last?.utf8.elementsEqual(id.utf8) == true
    else { throw CloudError.invalidResponse }
    try EndpointPolicy(server: account.server).davRoot(url)
    return id
  }

  func inspect(
    _ url: URL, credential: AccessCredential, requireEmpty: Bool = true, _ requireCurrent: Admission
  ) async throws -> RootObservation {
    var request = try self.request(url, method: "PROPFIND", credential: credential)
    request.setValue(requireEmpty ? "1" : "0", forHTTPHeaderField: "Depth")
    request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.httpBody = Data(Self.emptyRootProperties.utf8)
    let response = try await send(
      request, status: 207, limit: EncryptedRootMetadata.maximumBytes, requireCurrent)
    let row = try exactRow(response.body, at: url)
    let values = try EncryptedRootMetadata.values(row)
    guard let type = values["DAV:|resourcetype"], type.children.count == 1,
      let collection = type.children.first, collection.namespace == "DAV:",
      collection.name == "collection", collection.children.isEmpty,
      let id = values["http://owncloud.org/ns|fileid"], id.children.isEmpty,
      SpaceMembersParser.validText(id.text, maximum: 4_096),
      let version = values["DAV:|getetag"], version.children.isEmpty
    else { throw CloudError.invalidResponse }
    try type.requireWhitespace()
    try collection.requireWhitespace()
    let marker = values["ocrclone|integrity-id"]
    guard
      try row.direct("propstat").flatMap({ stat in
        try stat.only("prop").direct("integrity-id", namespace: "ocrclone")
      }).count == 1,
      marker?.children.isEmpty != false
    else { throw CloudError.invalidResponse }
    return RootObservation(
      id: id.text, etag: try OpenCloudClient.strongETag(version.text),
      proof: marker?.text.isEmpty == false ? marker?.text : nil)
  }

  func initialize(
    _ created: RootObservation, at url: URL, address: URL, token: String,
    credential: AccessCredential, _ requireCurrent: Admission
  ) async throws {
    // Check the immutable resource address just before dispatch. Reva addresses
    // metadata by ID. Its WebDAV API does not specify conditional property creation.
    let current = try await inspect(address, credential: credential, requireCurrent)
    guard created.id.utf8.elementsEqual(current.id.utf8),
      current.etag.utf8.elementsEqual(created.etag.utf8),
      created.proof == nil, current.proof == nil
    else { throw CloudError.invalidResponse }
    var request = try self.request(address, method: "PROPPATCH", credential: credential)
    request.setValue(current.etag, forHTTPHeaderField: "If-Match")
    request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.httpBody = Data(
      """
      <?xml version="1.0" encoding="utf-8"?><d:propertyupdate xmlns:d="DAV:" xmlns:v="ocrclone"><d:set><d:prop><v:integrity-id>\(token)</v:integrity-id></d:prop></d:set></d:propertyupdate>
      """.utf8)
    let acknowledgement = try await send(
      request, status: 207, limit: EncryptedRootMetadata.maximumBytes, requireCurrent)
    let row = try exactRow(acknowledgement.body, at: address)
    let values = try EncryptedRootMetadata.values(row)
    guard values.count == 1, let property = values["ocrclone|integrity-id"],
      property.children.isEmpty
    else { throw CloudError.invalidResponse }
    try property.requireWhitespace()
    let confirmed = try await inspect(url, credential: credential, requireCurrent)
    guard confirmed.id.utf8.elementsEqual(created.id.utf8),
      confirmed.proof?.utf8.elementsEqual(token.utf8) == true
    else { throw CloudError.invalidResponse }
  }

  private func exactRow(_ data: Data, at url: URL) throws -> SearchXMLNode {
    let root = try SearchXML.document(data)
    try root.requireWhitespace()
    guard root.name == "multistatus", root.namespace == "DAV:", root.children.count == 1,
      let row = root.children.first, row.name == "response", row.namespace == "DAV:",
      row.children.allSatisfy({
        $0.namespace == "DAV:" && ["href", "status", "propstat"].contains($0.name)
      })
    else { throw CloudError.invalidResponse }
    try row.requireWhitespace()
    let href = try row.only("href")
    guard href.children.isEmpty,
      let named = URL(string: href.text, relativeTo: url)?.absoluteURL
    else { throw CloudError.invalidResponse }
    try EndpointPolicy(server: account.server).sameOrigin(named)
    let expectedPath = url.cloudPathSegments
    let actualPath = named.cloudPathSegments
    guard expectedPath.count == actualPath.count,
      zip(expectedPath, actualPath).allSatisfy({ $0.utf8.elementsEqual($1.utf8) })
    else { throw CloudError.invalidResponse }
    return row
  }

  static func isProof(_ proof: String) -> Bool {
    guard (1...256).contains(proof.utf8.count), let bytes = Data(base64Encoded: proof),
      bytes.base64EncodedString() == proof,
      (try? RcloneCryptFileFraming.plaintextSize(forCiphertextSize: Int64(bytes.count))) == 36
    else { return false }
    return
      (try? RcloneCryptFileFraming.parseHeader(
        Data(bytes.prefix(RcloneCryptFileFraming.headerSize)))) != nil
  }

  func request(
    _ url: URL, method: String, credential: AccessCredential, allowQuery: Bool = false
  ) throws -> URLRequest {
    try EndpointPolicy(server: account.server).sameOrigin(url, allowQuery: allowQuery)
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.httpMethod = method
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/xml", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    return request
  }

  func check(_ requireCurrent: Admission) async throws {
    try Task.checkCancellation()
    try await requireCurrent()
    try Task.checkCancellation()
  }

  func send(
    _ request: URLRequest, status: Int, limit: Int, _ requireCurrent: Admission
  ) async throws -> HTTPResponse {
    try await check(requireCurrent)
    let response = try await transport.send(request, maximumResponseBytes: limit)
    try await check(requireCurrent)
    guard response.body.count <= limit, response.contentRange == nil, response.link == nil,
      let url = request.url,
      response.url?.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) == true
    else { throw CloudError.invalidResponse }
    guard response.status == status else { throw CloudError.http(response.status) }
    return response
  }

  private static let emptyRootProperties = """
    <?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone"><d:prop><d:resourcetype/><d:getetag/><oc:fileid/><v:integrity-id/></d:prop></d:propfind>
    """

  private struct ServerCapabilities: Decodable {
    let ocs: Container
    struct Container: Decodable {
      let meta: Metadata
      let data: Payload
    }
    struct Metadata: Decodable {
      let status: String
      let statuscode: Int
    }
    struct Payload: Decodable {
      let version: Version
    }
    struct Version: Decodable {
      let product: String
    }
  }
}
