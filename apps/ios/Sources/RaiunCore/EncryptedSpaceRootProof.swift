import Foundation

/// Wire-validated root evidence, not an authenticated password proof or vault grant.
public struct EncryptedSpaceRootProof: Sendable {
  public let locator: EncryptedSpaceLocator
  let davRootID: String
  /// Exact Base64 UTF-8 property bytes. The future vault owner must authenticate them.
  public let opaqueProof: Data

  /// The same-origin DAV root bound to this wire-validated proof.
  public var verifiedRootURL: URL { locator.advertisedRoot }

  fileprivate init(locator: EncryptedSpaceLocator, davRootID: String, opaqueProof: Data) {
    self.locator = locator
    self.davRootID = davRootID
    self.opaqueProof = opaqueProof
  }
}

public enum EncryptedSpaceProofError: Error, Equatable, Sendable {
  case staleLocator, proofUnavailable
}

/// Reads only a server-declared encrypted Space's exact root. No content is opened.
public struct EncryptedSpaceRootProofClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func fetch(for locator: EncryptedSpaceLocator, credential: AccessCredential) async throws
    -> EncryptedSpaceRootProof
  {
    try Task.checkCancellation()
    guard locator.accountID.utf8.elementsEqual(account.id.utf8),
      locator.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      locator.advertisedRoot.absoluteString.utf8.count <= 16_384
    else { throw EncryptedSpaceProofError.staleLocator }
    let policy = try EndpointPolicy(server: account.server)
    try policy.davRoot(locator.advertisedRoot)
    let spaces = try await OpenCloudClient(account: account, transport: transport)
      .listEncryptedSpaces(credential: credential)
    try Task.checkCancellation()
    let matches = spaces.filter { $0.id.utf8.elementsEqual(locator.id.utf8) }
    guard matches.count == 1, let current = matches.first,
      current.name.utf8.elementsEqual(locator.name.utf8),
      current.rootItemID.utf8.elementsEqual(locator.rootItemID.utf8),
      current.advertisedRoot.absoluteString.utf8.elementsEqual(
        locator.advertisedRoot.absoluteString.utf8),
      spaces.filter({
        $0.advertisedRoot.absoluteString.utf8.elementsEqual(
          current.advertisedRoot.absoluteString.utf8)
      }).count == 1
    else { throw EncryptedSpaceProofError.staleLocator }
    let response = try await EncryptedRootMetadata.fetch(
      at: current.advertisedRoot, credential: credential, transport: transport)
    let proof = try EncryptedRootMetadata.parse(response.body, locator: current, policy: policy)
    try Task.checkCancellation()
    return EncryptedSpaceRootProof(
      locator: current, davRootID: proof.davRootID, opaqueProof: proof.opaqueProof)
  }
}

enum EncryptedRootMetadata {
  static let maximumBytes = 64 * 1_024
  private static let uuidBytes: Int64 = 36

  static func fetch(
    at url: URL, credential: AccessCredential, transport: any HTTPTransport
  ) async throws -> HTTPResponse {
    try Task.checkCancellation()
    var request = URLRequest(url: url)
    request.httpMethod = "PROPFIND"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("0", forHTTPHeaderField: "Depth")
    request.setValue("application/xml", forHTTPHeaderField: "Accept")
    request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.httpBody = Data(Self.properties.utf8)
    let response: HTTPResponse
    do {
      response = try await transport.send(
        request, maximumResponseBytes: maximumBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    guard response.status == 207 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    return response
  }

  private static let properties = """
    <?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:ocrclone="ocrclone"><d:prop><d:resourcetype/><oc:fileid/><ocrclone:integrity-id/></d:prop></d:propfind>
    """

  /// DAV collections may add one terminal slash without changing the captured URI.
  static func sameCollection(_ lhs: URL, _ rhs: URL) -> Bool {
    func identity(_ url: URL) -> Data {
      let value = url.absoluteString
      return Data((value.hasSuffix("/") ? String(value.dropLast()) : value).utf8)
    }
    return identity(lhs) == identity(rhs)
  }

  static func parse(
    _ data: Data, locator: EncryptedSpaceLocator, policy: EndpointPolicy
  ) throws -> (davRootID: String, opaqueProof: Data) {
    try parse(
      data, expectedURL: locator.advertisedRoot, expectedID: locator.rootItemID,
      spaceIDForRootAlias: locator.id, policy: policy)
  }

  static func parse(
    _ data: Data, expectedURL: URL, expectedID: String, spaceIDForRootAlias: String? = nil,
    policy: EndpointPolicy
  ) throws -> (davRootID: String, opaqueProof: Data) {
    guard data.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard !data.contains(0), let text = String(validating: data, as: UTF8.self) else {
      throw CloudError.invalidResponse
    }
    let declaration = text.trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
    if declaration.hasPrefix("<?xml"), let end = declaration.range(of: "?>") {
      let header = declaration[..<end.lowerBound].lowercased().filter { !$0.isWhitespace }
      if let encoding = header.range(of: "encoding=") {
        let value = header[encoding.upperBound...]
        guard value.hasPrefix("\"utf-8\"") || value.hasPrefix("'utf-8'") else {
          throw CloudError.invalidResponse
        }
      }
    }
    let document = try SearchXML.document(data)
    try document.requireWhitespace()
    guard document.name == "multistatus", document.namespace == "DAV:",
      document.children.count == 1, let response = document.children.first,
      response.name == "response", response.namespace == "DAV:"
    else { throw CloudError.invalidResponse }
    try response.requireWhitespace()
    guard
      response.children.allSatisfy({
        $0.namespace == "DAV:" && ["href", "status", "propstat"].contains($0.name)
      })
    else { throw CloudError.invalidResponse }
    let href = try response.only("href")
    let hrefText = href.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard href.children.isEmpty, !hrefText.isEmpty, href.text.utf8.count <= 16_384,
      let url = URL(string: hrefText, relativeTo: expectedURL)?.absoluteURL
    else { throw CloudError.invalidResponse }
    try policy.sameOrigin(url)
    guard sameCollection(url, expectedURL) else {
      throw CloudError.invalidResponse
    }
    let properties = try values(response)
    guard let type = properties["DAV:|resourcetype"] else { throw CloudError.invalidResponse }
    try type.requireWhitespace()
    guard type.children.count == 1, let collection = type.children.first,
      collection.name == "collection", collection.namespace == "DAV:", collection.children.isEmpty
    else { throw CloudError.invalidResponse }
    try collection.requireWhitespace()
    guard let id = properties["http://owncloud.org/ns|fileid"], id.children.isEmpty else {
      throw CloudError.invalidResponse
    }
    let rootIDIsExact = id.text.utf8.elementsEqual(expectedID.utf8)
    let rootIDIsAlias =
      spaceIDForRootAlias?.utf8.elementsEqual(expectedID.utf8) == true
      && EndpointPolicy.matchesRepeatedDAVSpaceRootID(
        id.text, graphRootID: expectedID, rootPathComponent: expectedURL.cloudPathSegments.last)
    guard rootIDIsExact || rootIDIsAlias else { throw CloudError.invalidResponse }
    guard let token = properties["ocrclone|integrity-id"] else {
      throw EncryptedSpaceProofError.proofUnavailable
    }
    // Web and Android encrypt a 36-byte UUID. File shape cannot authenticate its contents.
    guard token.children.isEmpty, (1...256).contains(token.text.utf8.count),
      let ciphertext = Data(base64Encoded: token.text),
      ciphertext.base64EncodedString() == token.text,
      (try? RcloneCryptFileFraming.plaintextSize(forCiphertextSize: Int64(ciphertext.count)))
        == uuidBytes,
      (try? RcloneCryptFileFraming.parseHeader(
        Data(ciphertext.prefix(RcloneCryptFileFraming.headerSize)))) != nil
    else { throw CloudError.invalidResponse }
    return (id.text, Data(token.text.utf8))
  }

  static func values(_ response: SearchXMLNode) throws -> [String: SearchXMLNode] {
    let status = response.direct("status")
    guard status.count <= 1 else { throw CloudError.invalidResponse }
    if let status = status.first, try code(status) != 200 { throw CloudError.invalidResponse }
    var seen = Set<String>()
    var values: [String: SearchXMLNode] = [:]
    for stat in response.direct("propstat") {
      try stat.requireWhitespace()
      guard stat.children.count == 2 else { throw CloudError.invalidResponse }
      let status = try code(stat.only("status"))
      guard status == 200 || status == 404 else { throw CloudError.invalidResponse }
      let prop = try stat.only("prop")
      try prop.requireWhitespace()
      guard !prop.children.isEmpty else { throw CloudError.invalidResponse }
      for node in prop.children {
        let key = node.namespace + "|" + node.name
        guard seen.insert(key).inserted else { throw CloudError.invalidResponse }
        if status == 200 {
          values[key] = node
        } else {
          guard node.children.isEmpty else { throw CloudError.invalidResponse }
          try node.requireWhitespace()
        }
      }
    }
    return values
  }

  private static func code(_ node: SearchXMLNode) throws -> Int {
    guard node.children.isEmpty else { throw CloudError.invalidResponse }
    let parts = node.text.split(whereSeparator: { $0.isWhitespace })
    guard parts.count >= 2, ["HTTP/1.1", "HTTP/2", "HTTP/2.0"].contains(String(parts[0])),
      parts[1].utf8.count == 3, parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
      let code = Int(parts[1])
    else { throw CloudError.invalidResponse }
    return code
  }
}
