import Foundation

/// One root or a verified folder returned by the same vault's directory listing.
public struct EncryptedDirectory: Sendable {
  fileprivate let locator: EncryptedSpaceLocator
  fileprivate let url: URL
  fileprivate let lineage: [Data]

  public init(root proof: EncryptedSpaceRootProof) {
    self.init(
      locator: proof.locator, url: proof.locator.advertisedRoot,
      lineage: [Data(proof.davRootID.utf8)])
  }

  fileprivate init(locator: EncryptedSpaceLocator, url: URL, lineage: [Data]) {
    self.locator = locator
    self.url = url
    self.lineage = lineage
  }
}

/// A listed file's opaque identity, bound to the vault epoch that admitted the listing.
public struct EncryptedFile: Identifiable, Sendable {
  // DEV-LIMIT(IOS-020): keep the transport cap equal to the bounded codec's cap.
  private static let maximumCiphertextBytes = Int64(
    RcloneCryptFileFraming.headerSize + 2 * RcloneCryptFileFraming.ciphertextBlockSize)

  public let id: Data
  let locator: EncryptedSpaceLocator
  let sessionEpoch: UUID
  let url: URL
  let ciphertextBytes: Int
  let expectedPlaintextBytes: Int
  let strongETag: String

  fileprivate init?(
    id: Data, locator: EncryptedSpaceLocator, sessionEpoch: UUID, url: URL,
    ciphertextBytes: Int64, strongETag: String
  ) {
    guard ciphertextBytes <= Self.maximumCiphertextBytes, strongETag.utf8.count <= 1_024,
      let plaintextBytes = try? RcloneCryptFileFraming.plaintextSize(
        forCiphertextSize: ciphertextBytes), plaintextBytes > 0
    else { return nil }
    self.id = id
    self.locator = locator
    self.sessionEpoch = sessionEpoch
    self.url = url
    self.ciphertextBytes = Int(ciphertextBytes)
    self.expectedPlaintextBytes = Int(plaintextBytes)
    self.strongETag = strongETag
  }
}

/// The presentation layer must decode the name with the exact current vault
/// owner before displaying it. This type cannot become an ordinary CloudItem.
public struct EncryptedDirectoryEntry: Identifiable, Sendable {
  public let id: Data
  public let encodedName: String
  public let folder: EncryptedDirectory?
  public let file: EncryptedFile?
  public let ciphertextBytes: Int64?
  public let strongETag: String?
}

/// Reads encrypted metadata only. The caller rechecks its authenticated vault,
/// scene and account admission at each asynchronous boundary.
public struct EncryptedSpaceDirectoryClient: Sendable {
  private static let maximumBytes = 4 * 1_024 * 1_024
  private static let maximumEntries = 512
  private static let maximumDepth = 32
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  /// Supply the current vault epoch to admit file handles from this listing.
  public func children(
    of directory: EncryptedDirectory, credential: AccessCredential, sessionEpoch: UUID? = nil,
    requireSession: @Sendable () async throws -> Void
  ) async throws -> [EncryptedDirectoryEntry] {
    try Task.checkCancellation()
    let locator = directory.locator
    guard locator.accountID.utf8.elementsEqual(account.id.utf8),
      locator.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      (1...Self.maximumDepth).contains(directory.lineage.count)
    else { throw EncryptedSpaceProofError.staleLocator }
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(directory.url, in: locator.advertisedRoot)
    try await requireSession()
    try Task.checkCancellation()
    var request = URLRequest(url: directory.url)
    request.httpMethod = "PROPFIND"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("1", forHTTPHeaderField: "Depth")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.httpBody = Data(Self.properties.utf8)
    let response: HTTPResponse
    do {
      response = try await transport.send(request, maximumResponseBytes: Self.maximumBytes)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch let error as CloudError {
      throw error
    } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    try await requireSession()
    guard response.status == 207 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    let entries = try Self.parse(
      response.body, directory: directory, policy: policy, sessionEpoch: sessionEpoch)
    try await requireSession()
    try Task.checkCancellation()
    return entries
  }

  private static func parse(
    _ data: Data, directory: EncryptedDirectory, policy: EndpointPolicy, sessionEpoch: UUID?
  ) throws -> [EncryptedDirectoryEntry] {
    guard data.count <= maximumBytes else { throw CloudError.responseTooLarge }
    let requested = terminalSlashRemoved(directory.url.absoluteString)
    let prefix = requested + "/"
    let xml = try SearchXML.document(data)
    try xml.requireWhitespace()
    guard xml.name == "multistatus", xml.namespace == "DAV:",
      (1...(maximumEntries + 1)).contains(xml.children.count)
    else { throw CloudError.invalidResponse }
    var sawSelf = false
    var names = Set<Data>()
    var identifiers = Set(directory.lineage)
    identifiers.insert(Data(directory.locator.rootItemID.utf8))
    var entries: [EncryptedDirectoryEntry] = []
    for node in xml.children {
      try Task.checkCancellation()
      try node.requireWhitespace()
      guard node.name == "response", node.namespace == "DAV:",
        node.children.allSatisfy({
          $0.namespace == "DAV:" && ["href", "status", "propstat"].contains($0.name)
        })
      else { throw CloudError.invalidResponse }
      let href = try node.only("href")
      let path = href.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard href.children.isEmpty, (1...16_384).contains(path.utf8.count),
        let url = URL(string: path, relativeTo: directory.url)?.absoluteURL
      else { throw CloudError.invalidResponse }
      try policy.resource(url, in: directory.locator.advertisedRoot)
      let resource = terminalSlashRemoved(url.absoluteString)
      let values = try EncryptedRootMetadata.values(node)
      let identity = try itemIdentity(values)
      let folder = try isFolder(values)
      if resource.utf8.elementsEqual(requested.utf8) {
        guard !sawSelf, folder, identity == directory.lineage.last else {
          throw CloudError.invalidResponse
        }
        if directory.lineage.count > 1 { try rejectVaultMarker(values) }
        sawSelf = true
        continue
      }
      guard resource.utf8.starts(with: prefix.utf8),
        let name = String(validating: resource.utf8.dropFirst(prefix.utf8.count), as: UTF8.self),
        isEncodedName(name), names.insert(Data(name.lowercased().utf8)).inserted,
        identifiers.insert(identity).inserted
      else { throw CloudError.invalidResponse }
      if let reported = try value("http://owncloud.org/ns|name", in: values),
        !reported.utf8.elementsEqual(name.utf8)
      {
        throw CloudError.invalidResponse
      }
      try rejectVaultMarker(values)
      let child =
        folder
        ? EncryptedDirectory(
          locator: directory.locator, url: url, lineage: directory.lineage + [identity])
        : nil
      let length = try ciphertextLength(values, folder: folder)
      let reportedETag = try value("DAV:|getetag", in: values)
      let etag = try? OpenCloudClient.strongETag(reportedETag)
      let file: EncryptedFile?
      if let length, let etag, let sessionEpoch,
        let direct = try? policy.child(
          name: name, parent: directory.url, root: directory.locator.advertisedRoot),
        direct.absoluteString.utf8.elementsEqual(url.absoluteString.utf8)
      {
        file = EncryptedFile(
          id: identity, locator: directory.locator, sessionEpoch: sessionEpoch, url: direct,
          ciphertextBytes: length, strongETag: etag)
      } else {
        file = nil
      }
      entries.append(
        EncryptedDirectoryEntry(
          id: identity, encodedName: name, folder: child, file: file,
          ciphertextBytes: length, strongETag: etag))
    }
    guard sawSelf else { throw CloudError.invalidResponse }
    return entries
  }

  private static func rejectVaultMarker(_ values: [String: SearchXMLNode]) throws {
    let marker = try value("ocrclone|integrity-id", in: values)
    let type = try value("DAV:|getcontenttype", in: values)
    guard marker?.isEmpty != false,
      type?.trimmingCharacters(in: .whitespacesAndNewlines) != "application/vnd.opencloud.vault"
    else { throw CloudError.vaultUnsupported }
  }

  private static func itemIdentity(_ values: [String: SearchXMLNode]) throws -> Data {
    let identity = try value("http://owncloud.org/ns|fileid", in: values)
    let fallback = try value("http://owncloud.org/ns|id", in: values)
    guard let id = identity ?? fallback, (1...4_096).contains(id.utf8.count),
      !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidResponse }
    return Data(id.utf8)
  }

  private static func isFolder(_ values: [String: SearchXMLNode]) throws -> Bool {
    guard let node = values["DAV:|resourcetype"] else { throw CloudError.invalidResponse }
    try node.requireWhitespace()
    guard !node.children.isEmpty else { return false }
    let collection = try node.only("collection")
    guard node.children.count == 1, collection.children.isEmpty else {
      throw CloudError.invalidResponse
    }
    try collection.requireWhitespace()
    return true
  }

  private static func ciphertextLength(_ values: [String: SearchXMLNode], folder: Bool) throws
    -> Int64?
  {
    guard !folder else { return nil }
    let length = try value("DAV:|getcontentlength", in: values)
    let fallback = try value("http://owncloud.org/ns|size", in: values)
    guard let raw = length ?? fallback, let bytes = Int64(raw), bytes >= 0, raw == String(bytes)
    else { throw CloudError.invalidResponse }
    return bytes
  }

  private static func value(_ key: String, in values: [String: SearchXMLNode]) throws -> String? {
    guard let node = values[key] else { return nil }
    guard node.children.isEmpty else { throw CloudError.invalidResponse }
    return node.text
  }

  private static func isEncodedName(_ name: String) -> Bool {
    (1...3_277).contains(name.utf8.count)
      && name.utf8.allSatisfy {
        (48...57).contains($0) || (65...86).contains($0) || (97...118).contains($0)
      }
  }

  private static func terminalSlashRemoved(_ path: String) -> String {
    path.hasSuffix("/") ? String(path.dropLast()) : path
  }

  private static let properties = """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      <d:prop><d:resourcetype/><d:getcontentlength/><d:getcontenttype/><d:getetag/>
        <oc:fileid/><oc:id/><oc:name/><oc:size/><v:integrity-id/></d:prop>
    </d:propfind>
    """
}
