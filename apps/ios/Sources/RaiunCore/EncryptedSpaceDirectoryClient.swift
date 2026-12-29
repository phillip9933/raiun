import Foundation

enum EncryptedReadScope: Sendable {
  case space(EncryptedSpaceLocator)
  case folder(EncryptedFolderLocator)

  var rootItemID: String {
    switch self {
    case .space(let locator): locator.rootItemID
    case .folder(let locator): locator.targetID
    }
  }

  func requireAccount(_ account: CloudAccount) throws {
    let owner =
      switch self {
      case .space(let locator): (locator.accountID, locator.server)
      case .folder(let locator): (locator.accountID, locator.server)
      }
    guard owner.0.utf8.elementsEqual(account.id.utf8),
      owner.1.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw EncryptedSpaceProofError.staleLocator }
  }

  func hasSameIdentity(as other: Self) -> Bool {
    func exact(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
    func exactURL(_ a: URL, _ b: URL) -> Bool { exact(a.absoluteString, b.absoluteString) }
    switch (self, other) {
    case (.space(let a), .space(let b)):
      return exact(a.accountID, b.accountID) && exactURL(a.server, b.server) && exact(a.id, b.id)
        && exact(a.rootItemID, b.rootItemID) && exactURL(a.advertisedRoot, b.advertisedRoot)
    case (.folder(let a), .folder(let b)):
      return exact(a.accountID, b.accountID) && exactURL(a.server, b.server)
        && exact(a.space.id, b.space.id) && exact(a.space.rootItemID, b.space.rootItemID)
        && exactURL(a.space.davRoot, b.space.davRoot)
        && exact(a.parentID, b.parentID) && exactURL(a.parent, b.parent)
        && exact(a.targetID, b.targetID) && exactURL(a.target, b.target)
    default:
      return false
    }
  }

  func requireResource(
    _ url: URL, policy: EndpointPolicy, allowRoot: Bool = true
  ) throws {
    switch self {
    case .space(let locator):
      try policy.resource(url, in: locator.advertisedRoot, allowRoot: allowRoot)
    case .folder(let locator):
      try policy.vaultFolderResource(
        url, in: locator.target, ordinarySpaceRoot: locator.space.davRoot, allowRoot: allowRoot)
    }
  }
}

/// One root or a verified folder returned by the same vault's directory listing.
public struct EncryptedDirectory: Sendable {
  let scope: EncryptedReadScope
  let url: URL
  let lineage: [Data]

  public init(root proof: EncryptedSpaceRootProof) {
    self.init(
      scope: .space(proof.locator), url: proof.locator.advertisedRoot,
      lineage: [Data(proof.davRootID.utf8)])
  }

  public init(root proof: EncryptedFolderRootProof) {
    self.init(
      scope: .folder(proof.locator), url: proof.locator.target,
      lineage: [Data(proof.locator.targetID.utf8)])
  }

  public func sameVaultLocation(as other: EncryptedDirectory) -> Bool {
    scope.hasSameIdentity(as: other.scope) && lineage == other.lineage
      && url.absoluteString.utf8.elementsEqual(other.url.absoluteString.utf8)
  }

  fileprivate init(scope: EncryptedReadScope, url: URL, lineage: [Data]) {
    self.scope = scope
    self.url = url
    self.lineage = lineage
  }
}

/// A listed file's opaque identity, bound to the vault epoch that admitted the listing.
public struct EncryptedFile: Identifiable, Sendable {
  // DEV-LIMIT(IOS-020): keep the transport cap equal to the bounded codec's cap.
  static let maximumCiphertextBytes =
    (try? RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: 32 * 1_024 * 1_024)) ?? 0

  public let id: Data
  let scope: EncryptedReadScope
  let sessionEpoch: UUID
  let url: URL
  let ciphertextBytes: Int
  let expectedPlaintextBytes: Int
  let strongETag: String

  /// The checked listing retains the original spelling for HTTP requests.
  /// The codec emits the canonical spelling of the same base32 component.
  public func hasEncodedName(_ canonicalName: String) -> Bool {
    url.lastPathComponent.lowercased().utf8.elementsEqual(canonicalName.lowercased().utf8)
  }

  fileprivate init?(
    id: Data, scope: EncryptedReadScope, sessionEpoch: UUID, url: URL,
    ciphertextBytes: Int64, strongETag: String
  ) {
    guard ciphertextBytes <= Self.maximumCiphertextBytes, strongETag.utf8.count <= 1_024,
      let plaintextBytes = try? RcloneCryptFileFraming.plaintextSize(
        forCiphertextSize: ciphertextBytes), plaintextBytes > 0
    else { return nil }
    self.id = id
    self.scope = scope
    self.sessionEpoch = sessionEpoch
    self.url = url
    self.ciphertextBytes = Int(ciphertextBytes)
    self.expectedPlaintextBytes = Int(plaintextBytes)
    self.strongETag = strongETag
  }
}

/// A still image type selected from a filename decoded under the active vault.
/// The native preview also verifies the actual container and image data.
public enum EncryptedStillImageFormat: Sendable {
  case jpeg, png, heic, webP

  public init?(fileName: String) {
    switch (fileName as NSString).pathExtension.lowercased() {
    case "jpg", "jpeg": self = .jpeg
    case "png": self = .png
    case "heic", "heif": self = .heic
    case "webp": self = .webP
    default: return nil
    }
  }
}

/// The presentation layer must decode the name with the exact current vault
/// owner before displaying it. This type cannot become an ordinary CloudItem.
public struct EncryptedDirectoryEntry: Identifiable, Sendable {
  public let id: Data
  public let encodedName: String
  public let folder: EncryptedDirectory?
  let listedParent: EncryptedDirectory
  let listedURL: URL
  let sessionEpoch: UUID?
  fileprivate let previewCandidate: EncryptedFile?

  /// Offline storage and edit operations retain their original size limit.
  public var file: EncryptedFile? {
    guard let previewCandidate,
      previewCandidate.ciphertextBytes <= EncryptedOfflineFileEnvelope.maximumCiphertextBytes
    else { return nil }
    return previewCandidate
  }

  func replacementFile(format: EncryptedVaultDraftEnvelope.Format) -> EncryptedFile? {
    switch format {
    case .offline: file
    case .onlineText: previewCandidate
    }
  }

  /// A bounded online-only text candidate from this live listing.
  public func onlineTextFile(named name: String) -> EncryptedFile? {
    guard ["txt", "md", "markdown"].contains((name as NSString).pathExtension.lowercased())
    else { return nil }
    return previewCandidate
  }

  public func hasLargeOnlineText(named name: String) -> Bool {
    guard let candidate = onlineTextFile(named: name) else { return false }
    return candidate.expectedPlaintextBytes > EncryptedOfflineFileEnvelope.maximumPlaintextBytes
  }

  /// Transfers are file-backed and never broaden the in-memory preview budget.
  public var onlineTransfer: EncryptedVaultDownload? {
    guard let sessionEpoch else { return nil }
    return try? EncryptedVaultDownload(entry: self, in: listedParent, sessionEpoch: sessionEpoch)
  }

  /// Only use after decoding the name under the matching live vault session.
  public func onlineMediaFile(named decodedName: String) -> EncryptedFile? {
    Self.supportsMediaPreview(named: decodedName) ? previewCandidate : nil
  }

  static func supportsMediaPreview(named decodedName: String) -> Bool {
    (decodedName as NSString).pathExtension.lowercased() == "pdf"
      || EncryptedStillImageFormat(fileName: decodedName) != nil
  }

  public let ciphertextBytes: Int64?
  public let strongETag: String?
}

/// Reads encrypted metadata only. The caller rechecks its authenticated vault,
/// scene and account admission at each asynchronous boundary.
public struct EncryptedSpaceDirectoryClient: Sendable {
  private static let maximumBytes = 4 * 1_024 * 1_024
  static let maximumEntries = 512
  static let maximumDepth = 32
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  /// Supply the current vault epoch to admit file handles from this listing.
  public func children(
    of directory: EncryptedDirectory, credential: AccessCredential, sessionEpoch: UUID? = nil,
    requireCompleteResponse: Bool = false, requireSession: @Sendable () async throws -> Void
  ) async throws -> [EncryptedDirectoryEntry] {
    try Task.checkCancellation()
    try directory.scope.requireAccount(account)
    guard (1...Self.maximumDepth).contains(directory.lineage.count)
    else { throw EncryptedSpaceProofError.staleLocator }
    let policy = try EndpointPolicy(server: account.server)
    try directory.scope.requireResource(directory.url, policy: policy)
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
    if requireCompleteResponse {
      guard response.link == nil, let url = response.url,
        EncryptedRootMetadata.sameCollection(url, directory.url)
      else { throw CloudError.invalidResponse }
    }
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
    identifiers.insert(Data(directory.scope.rootItemID.utf8))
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
      try directory.scope.requireResource(url, policy: policy)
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
          scope: directory.scope, url: url, lineage: directory.lineage + [identity])
        : nil
      let length = try ciphertextLength(values, folder: folder)
      let reportedETag = try value("DAV:|getetag", in: values)
      let etag = try? OpenCloudClient.strongETag(reportedETag)
      let file: EncryptedFile?
      let direct = directory.url.appendingPathComponent(name)
      if let length, let etag, let sessionEpoch,
        direct.absoluteString.utf8.elementsEqual(url.absoluteString.utf8)
      {
        file = EncryptedFile(
          id: identity, scope: directory.scope, sessionEpoch: sessionEpoch, url: direct,
          ciphertextBytes: length, strongETag: etag)
      } else {
        file = nil
      }
      entries.append(
        EncryptedDirectoryEntry(
          id: identity, encodedName: name, folder: child, listedParent: directory,
          listedURL: url, sessionEpoch: sessionEpoch, previewCandidate: file,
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

  static func isEncodedName(_ name: String) -> Bool {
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
