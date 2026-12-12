import Foundation

/// The server's authenticated web route. It carries no share grant or file revision.
public struct PermanentFileLink: Sendable {
  fileprivate let url: URL

  /// Call only after rechecking the owning account and scene for the explicit user action.
  public func urlForUserAction() -> URL { url }

  public func matches(input: String) -> Bool {
    guard let input = PermanentFileLinkClient.pastedValue(input) else { return false }
    return url.absoluteString.utf8.elementsEqual(input.utf8)
  }
}

/// Reads permanent links only for currently admitted ordinary browser items.
public struct PermanentFileLinkClient: Sendable {
  static let maximumResponseBytes = 64 * 1_024
  private static let maximumPasteLength = 4_096
  private static let maximumURLBytes = 16_384
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  /// Matches one ordinary item in the caller's current listing. The caller must
  /// still retrieve its verified link before opening it under current admission.
  public static func candidate(for input: String, server: URL, items: [CloudItem]) throws
    -> CloudItem
  {
    guard let input = pastedValue(input) else { throw CloudError.invalidEndpoint }
    let policy = try EndpointPolicy(server: server)
    let reference = try webReference(input, policy: policy)
    let matches = Array(items.lazy.filter { $0.id.utf8.elementsEqual(reference.id.utf8) }.prefix(2))
    guard matches.count == 1, let item = matches.first else {
      throw CloudError.preconditionRequired
    }
    guard !item.isEncryptedBoundary, !isVaultType(item.listedContentType) else {
      throw CloudError.vaultUnsupported
    }
    try policy.sameOrigin(item.url)
    try policy.refuseVault(item.url)
    try EndpointPolicy.validateName(item.name)
    return item
  }

  public func retrieve(
    for item: CloudItem, parent: URL, in space: CloudSpace, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> PermanentFileLink {
    try Task.checkCancellation()
    guard space.isPersonal == true || space.isProject == true else {
      throw CloudError.invalidEndpoint
    }
    guard !item.isEncryptedBoundary, !Self.isVaultType(item.listedContentType) else {
      throw CloudError.vaultUnsupported
    }
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(item.url, in: space.davRoot, allowRoot: false)
    let child = try policy.child(name: item.name, parent: parent, root: space.davRoot)
    guard Self.sameItemURL(item.url, child, isFolder: item.isFolder),
      Self.isValidID(item.id)
    else { throw CloudError.invalidResponse }
    let etag = item.isFolder ? nil : try OpenCloudClient.strongETag(item.etag)
    var request = URLRequest(url: item.url)
    request.httpMethod = "PROPFIND"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("0", forHTTPHeaderField: "Depth")
    request.setValue("application/xml", forHTTPHeaderField: "Accept")
    request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    request.httpBody = Data(Self.properties.utf8)
    try await requireCurrent()
    try Task.checkCancellation()
    let response: HTTPResponse
    do {
      response = try await transport.send(request, maximumResponseBytes: Self.maximumResponseBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    guard response.body.count <= Self.maximumResponseBytes else {
      throw CloudError.responseTooLarge
    }
    guard response.status == 207 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil,
      response.url?.absoluteString.utf8.elementsEqual(item.url.absoluteString.utf8) == true
    else { throw CloudError.invalidResponse }
    let link = try Self.parse(response.body, item: item, space: space, policy: policy, etag: etag)
    try await requireCurrent()
    try Task.checkCancellation()
    return link
  }

  private static let ownCloud = "http://owncloud.org/ns"
  private static let contentTypeKey = "DAV:|getcontenttype"
  private static let integrityKey = "ocrclone|integrity-id"
  private static let invalidID = CharacterSet.controlCharacters.union(
    CharacterSet(charactersIn: "/\\%?#"))
  private static let properties = """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone"><d:prop>
    <d:resourcetype/><d:getetag/><d:getcontenttype/><oc:fileid/><oc:id/><oc:privatelink/><v:integrity-id/>
    </d:prop></d:propfind>
    """

  private static func parse(
    _ data: Data, item: CloudItem, space: CloudSpace, policy: EndpointPolicy, etag: String?
  ) throws -> PermanentFileLink {
    try requireUTF8(data)
    let document = try SearchXML.document(data)
    try document.requireWhitespace()
    guard document.name == "multistatus", document.namespace == "DAV:",
      document.children.count == 1, let response = document.children.first,
      response.name == "response", response.namespace == "DAV:",
      response.children.allSatisfy({
        $0.namespace == "DAV:" && ["href", "status", "propstat"].contains($0.name)
      })
    else { throw CloudError.invalidResponse }
    try response.requireWhitespace()
    let hrefNode = try response.only("href")
    guard hrefNode.children.isEmpty else { throw CloudError.invalidResponse }
    let href = try davURL(hrefNode.text, relativeTo: item.url)
    try policy.resource(href, in: space.davRoot, allowRoot: false)
    guard sameItemURL(href, item.url, isFolder: item.isFolder) else {
      throw CloudError.preconditionRequired
    }

    let values = try EncryptedRootMetadata.values(response)
    try requireOrdinary(response, values: values)
    guard let type = values["DAV:|resourcetype"] else { throw CloudError.invalidResponse }
    try type.requireWhitespace()
    guard type.children.count == (item.isFolder ? 1 : 0) else {
      throw CloudError.preconditionRequired
    }
    if item.isFolder {
      let collection = try type.only("collection")
      guard collection.children.isEmpty else { throw CloudError.invalidResponse }
      try collection.requireWhitespace()
    }
    let ids = ["fileid", "id"].compactMap { values[ownCloud + "|" + $0] }
    guard !ids.isEmpty else { throw CloudError.invalidResponse }
    guard ids.allSatisfy({ $0.children.isEmpty && $0.text.utf8.elementsEqual(item.id.utf8) }) else {
      throw CloudError.preconditionRequired
    }
    if let etag {
      guard let version = values["DAV:|getetag"], version.children.isEmpty,
        version.text.utf8.elementsEqual(etag.utf8)
      else { throw CloudError.preconditionRequired }
    }
    guard let link = values[ownCloud + "|privatelink"], link.children.isEmpty else {
      throw CloudError.invalidResponse
    }
    let reference = try webReference(link.text, policy: policy)
    guard reference.id.utf8.elementsEqual(item.id.utf8) else {
      throw CloudError.invalidEndpoint
    }
    return PermanentFileLink(url: reference.url)
  }

  private static func requireOrdinary(
    _ response: SearchXMLNode, values: [String: SearchXMLNode]
  ) throws {
    let reported = try response.direct("propstat").flatMap { stat in
      try stat.only("prop").children.map { $0.namespace + "|" + $0.name }
    }
    let type = values[contentTypeKey]
    let integrity = values[integrityKey]
    guard reported.contains(contentTypeKey), reported.contains(integrityKey),
      type?.children.isEmpty ?? true, integrity?.children.isEmpty ?? true
    else { throw CloudError.invalidResponse }
    guard !isVaultType(type?.text),
      (integrity?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
    else { throw CloudError.vaultUnsupported }
  }

  private static func isVaultType(_ value: String?) -> Bool {
    value?.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first?
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      == "application/vnd.opencloud.vault"
  }

  private static func requireUTF8(_ data: Data) throws {
    guard !data.contains(0), let text = String(validating: data, as: UTF8.self) else {
      throw CloudError.invalidResponse
    }
    let declaration = text.trimmingCharacters(
      in: CharacterSet.whitespacesAndNewlines.union(
        CharacterSet(charactersIn: "\u{feff}")))
    guard declaration.hasPrefix("<?xml"), let end = declaration.range(of: "?>") else { return }
    let header = declaration[..<end.lowerBound].lowercased().filter { !$0.isWhitespace }
    if let encoding = header.range(of: "encoding=") {
      let value = header[encoding.upperBound...]
      guard value.hasPrefix("\"utf-8\"") || value.hasPrefix("'utf-8'") else {
        throw CloudError.invalidResponse
      }
    }
  }

  private static func reference(_ raw: String) throws -> (URLComponents, URL) {
    guard (1...maximumURLBytes).contains(raw.utf8.count),
      !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      let components = URLComponents(string: raw), let url = components.url,
      url.absoluteString.utf8.elementsEqual(raw.utf8)
    else { throw CloudError.invalidEndpoint }
    return (components, url)
  }

  private static func davURL(_ raw: String, relativeTo item: URL) throws -> URL {
    let (components, url) = try reference(raw)
    if components.scheme != nil { return url }
    guard raw.hasPrefix("/"), !raw.hasPrefix("//"),
      components.host == nil, components.query == nil, components.fragment == nil,
      var origin = URLComponents(url: item, resolvingAgainstBaseURL: false)
    else { throw CloudError.invalidEndpoint }
    // Assign the encoded path directly so URL resolution cannot erase traversal.
    origin.percentEncodedPath = components.percentEncodedPath
    guard let result = origin.url else { throw CloudError.invalidEndpoint }
    return result
  }

  fileprivate static func pastedValue(_ input: String) -> String? {
    guard input.utf16.prefix(maximumPasteLength + 1).count <= maximumPasteLength else { return nil }
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func isValidID(_ id: String) -> Bool {
    (1...4_096).contains(id.utf8.count)
      && id == id.trimmingCharacters(in: .whitespacesAndNewlines)
      && id != "." && id != ".." && id.rangeOfCharacter(from: invalidID) == nil
  }

  private static func webReference(_ raw: String, policy: EndpointPolicy) throws
    -> (url: URL, id: String)
  {
    let (components, url) = try reference(raw)
    try policy.sameOrigin(url)
    let base = policy.server.cloudPathSegments
    let segments = components.percentEncodedPath.split(separator: "/")
    guard !components.percentEncodedPath.hasSuffix("/"), segments.count == base.count + 2,
      segments[base.count] == "f",
      zip(base, segments).allSatisfy({ expected, segment in
        segment.removingPercentEncoding?.utf8.elementsEqual(expected.utf8) == true
      }),
      let id = segments.last?.removingPercentEncoding, isValidID(id)
    else { throw CloudError.invalidEndpoint }
    return (url, id)
  }

  private static func sameItemURL(_ lhs: URL, _ rhs: URL, isFolder: Bool) -> Bool {
    isFolder
      ? EncryptedRootMetadata.sameCollection(lhs, rhs)
      : lhs.absoluteString.utf8.elementsEqual(rhs.absoluteString.utf8)
  }
}
