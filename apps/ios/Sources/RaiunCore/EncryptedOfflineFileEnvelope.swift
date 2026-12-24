import CryptoKit
import Foundation

/// A stable opaque name and a revision-bound authorization to retain one listed vault file.
/// The only public value is the opaque name; identity fields remain in memory for sealing.
public struct EncryptedOfflineFileIdentity: Sendable, Hashable {
  public let cacheName: String

  fileprivate let stableIdentity: Data
  fileprivate let authenticatedData: Data
  fileprivate let draftIdentity: Data
  fileprivate let ciphertextBytes: Int
  fileprivate let expectedPlaintextBytes: Int

  /// Create this only from a file handle returned by the exact current vault listing.
  public init(
    file: EncryptedFile, in directory: EncryptedDirectory, account: CloudAccount,
    sessionEpoch: UUID
  ) throws {
    guard file.expectedPlaintextBytes <= EncryptedOfflineFileEnvelope.maximumPlaintextBytes else {
      throw EncryptedSpaceProofError.staleLocator
    }
    try self.init(
      file: file, in: directory, account: account, sessionEpoch: sessionEpoch,
      maximumCiphertextBytes: EncryptedOfflineFileEnvelope.maximumCiphertextBytes)
  }

  /// Media from the matching live vault listing uses the preview size limit.
  public init(
    media file: EncryptedFile, named name: String, in directory: EncryptedDirectory,
    account: CloudAccount, sessionEpoch: UUID
  ) throws {
    guard EncryptedDirectoryEntry.supportsMediaPreview(named: name) else {
      throw EncryptedSpaceProofError.staleLocator
    }
    try self.init(
      file: file, in: directory, account: account, sessionEpoch: sessionEpoch,
      maximumCiphertextBytes: Int(EncryptedFile.maximumCiphertextBytes))
  }

  /// A live, listed text file can identify a separate online-only draft.
  /// It does not grant permission to save or read an offline snapshot.
  public init(
    onlineText file: EncryptedFile, in directory: EncryptedDirectory,
    account: CloudAccount, sessionEpoch: UUID
  ) throws {
    try self.init(
      file: file, in: directory, account: account, sessionEpoch: sessionEpoch,
      maximumCiphertextBytes: Int(EncryptedFile.maximumCiphertextBytes))
  }

  init(
    file: EncryptedFile, in directory: EncryptedDirectory, account: CloudAccount,
    sessionEpoch: UUID, maximumCiphertextBytes: Int
  ) throws {
    try file.scope.requireAccount(account)
    guard file.sessionEpoch == sessionEpoch,
      file.scope.hasSameIdentity(as: directory.scope),
      (1...4_096).contains(file.id.count),
      (1...1_024).contains(file.strongETag.utf8.count),
      (try? OpenCloudClient.strongETag(file.strongETag)) == file.strongETag,
      file.ciphertextBytes > 0,
      file.ciphertextBytes <= maximumCiphertextBytes,
      file.expectedPlaintextBytes > 0
    else { throw EncryptedSpaceProofError.staleLocator }

    let policy = try EndpointPolicy(server: account.server)
    try directory.scope.requireResource(directory.url, policy: policy)
    try directory.scope.requireResource(file.url, policy: policy, allowRoot: false)

    let parent = Self.withoutTerminalSlash(directory.url.absoluteString)
    let prefix = parent + "/"
    let resource = Self.withoutTerminalSlash(file.url.absoluteString)
    guard resource.utf8.starts(with: prefix.utf8),
      let leaf = String(bytes: resource.utf8.dropFirst(prefix.utf8.count), encoding: .utf8),
      !leaf.isEmpty, !leaf.contains("/"), file.url.query == nil, file.url.fragment == nil
    else { throw EncryptedSpaceProofError.staleLocator }

    var stable = Self.frame("raiun-encrypted-offline-file-v1")
    Self.appendScope(directory.scope, to: &stable)
    Self.append(directory.lineage, to: &stable)
    Self.append(file.id, to: &stable)
    Self.append(file.url.absoluteString, to: &stable)

    var authenticated = Self.frame("raiun-encrypted-offline-revision-v1")
    Self.append(stable, to: &authenticated)
    Self.append(file.strongETag, to: &authenticated)
    Self.append(UInt64(file.ciphertextBytes), to: &authenticated)
    Self.append(UInt64(file.expectedPlaintextBytes), to: &authenticated)

    self.draftIdentity = Self.draftBinding(scope: directory.scope, id: file.id)
    self.stableIdentity = stable
    self.authenticatedData = authenticated
    self.ciphertextBytes = file.ciphertextBytes
    self.expectedPlaintextBytes = file.expectedPlaintextBytes
    self.cacheName = SHA256.hash(data: stable).map { String(format: "%02x", $0) }.joined()
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.stableIdentity == rhs.stableIdentity
      && lhs.authenticatedData == rhs.authenticatedData
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(stableIdentity)
    hasher.combine(authenticatedData)
  }

  fileprivate func require(_ ciphertext: EncryptedFileCiphertext) throws {
    guard ciphertext.bytes.count == ciphertextBytes,
      ciphertext.expectedPlaintextBytes == expectedPlaintextBytes,
      (try? RcloneCryptFileFraming.plaintextSize(
        forCiphertextSize: Int64(ciphertext.bytes.count))) == Int64(expectedPlaintextBytes),
      (try? RcloneCryptFileFraming.parseHeader(
        Data(ciphertext.bytes.prefix(RcloneCryptFileFraming.headerSize)))) != nil
    else { throw EncryptedOfflineFileEnvelope.Error.invalidCiphertext }
  }

  /// Persist only a fingerprint of the exact admitted directory and vault proof.
  static func directoryFingerprint(_ directory: EncryptedDirectory, proof: Data) -> Data {
    var identity = frame("raiun-vault-directory-v1")
    appendScope(directory.scope, to: &identity)
    append(directory.lineage, to: &identity)
    append(directory.url.absoluteString, to: &identity)
    append(proof, to: &identity)
    return Data(SHA256.hash(data: identity))
  }

  fileprivate static func draftBinding(scope: EncryptedReadScope, id: Data) -> Data {
    var binding = frame("raiun-vault-draft-resource-v1")
    appendScope(scope, to: &binding)
    append(id, to: &binding)
    return binding
  }

  private static func appendScope(_ scope: EncryptedReadScope, to data: inout Data) {
    switch scope {
    case .space(let locator):
      append("space", to: &data)
      append(locator.accountID, to: &data)
      append(locator.server.absoluteString, to: &data)
      append(locator.id, to: &data)
      append(locator.rootItemID, to: &data)
      append(locator.advertisedRoot.absoluteString, to: &data)
    case .folder(let locator):
      append("folder", to: &data)
      append(locator.accountID, to: &data)
      append(locator.server.absoluteString, to: &data)
      append(locator.space.id, to: &data)
      append(locator.space.rootItemID, to: &data)
      append(locator.space.davRoot.absoluteString, to: &data)
      append(locator.parentID, to: &data)
      append(locator.parent.absoluteString, to: &data)
      append(locator.targetID, to: &data)
      append(locator.target.absoluteString, to: &data)
    }
  }

  private static func frame(_ value: String) -> Data {
    var data = Data()
    append(value, to: &data)
    return data
  }

  private static func append(_ value: String, to data: inout Data) {
    append(Data(value.utf8), to: &data)
  }

  private static func append(_ values: [Data], to data: inout Data) {
    append(UInt64(values.count), to: &data)
    for value in values { append(value, to: &data) }
  }

  private static func append(_ value: Data, to data: inout Data) {
    append(UInt64(value.count), to: &data)
    data.append(value)
  }

  private static func append(_ value: UInt64, to data: inout Data) {
    var bigEndian = value.bigEndian
    withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
  }

  private static func withoutTerminalSlash(_ value: String) -> String {
    value.hasSuffix("/") ? String(value.dropLast()) : value
  }
}

/// AES-GCM protection for already encrypted vault bytes. This type never handles plaintext.
public enum EncryptedOfflineFileEnvelope {
  public enum Error: Swift.Error, Equatable {
    case invalidCiphertext
    case invalidEnvelope
    case authenticationFailed
  }

  public static let maximumCiphertextBytes = Int(
    RcloneCryptFileFraming.headerSize + 4 * RcloneCryptFileFraming.ciphertextBlockSize)
  public static let maximumPlaintextBytes = 262_144
  private static let aesGCMOverhead = 12 + 16

  /// Includes the largest allowed Rclone ciphertext and AES-GCM nonce/tag overhead.
  public static let maximumStoredBytes = maximumCiphertextBytes + aesGCMOverhead
  public static let maximumMediaStoredBytes =
    Int(EncryptedFile.maximumCiphertextBytes) + aesGCMOverhead

  public static func seal(
    _ ciphertext: EncryptedFileCiphertext, for identity: EncryptedOfflineFileIdentity,
    using key: SymmetricKey
  ) throws -> Data {
    try identity.require(ciphertext)
    guard key.bitCount == 256 else { throw Error.invalidEnvelope }
    do {
      let box = try AES.GCM.seal(
        ciphertext.bytes, using: key, authenticating: identity.authenticatedData)
      guard let combined = box.combined, combined.count <= maximumMediaStoredBytes else {
        throw Error.invalidEnvelope
      }
      return combined
    } catch let error as Error { throw error } catch { throw Error.invalidEnvelope }
  }

  public static func open(
    _ sealed: Data, for identity: EncryptedOfflineFileIdentity, using key: SymmetricKey
  ) throws -> EncryptedFileCiphertext {
    guard key.bitCount == 256, sealed.count <= maximumMediaStoredBytes,
      sealed.count == identity.ciphertextBytes + aesGCMOverhead
    else { throw Error.invalidEnvelope }
    do {
      let box = try AES.GCM.SealedBox(combined: sealed)
      let bytes = try AES.GCM.open(box, using: key, authenticating: identity.authenticatedData)
      let result = EncryptedFileCiphertext(
        bytes: bytes, expectedPlaintextBytes: identity.expectedPlaintextBytes)
      try identity.require(result)
      return result
    } catch let error as Error { throw error } catch {
      throw Error.authenticationFailed
    }
  }
}

/// A stable, account-scoped draft address and its original listed version.
/// Snapshot copies need neither a DAV handle nor the original URL or ETag.
public struct EncryptedDraftTarget: Sendable {
  let address: Data
  let version: Data
  fileprivate let legacyAddress: Data?

  public var cacheName: String { address.map { String(format: "%02x", $0) }.joined() }

  fileprivate init(_ file: EncryptedOfflineFileIdentity) {
    address = Data(SHA256.hash(data: file.draftIdentity))
    version = Data(SHA256.hash(data: file.authenticatedData))
    legacyAddress = file.draftIdentity
  }

  init(snapshotAddress: Data, version: Data) throws {
    guard snapshotAddress.count == 32, version.count == 32 else {
      throw EncryptedFolderSnapshot.Failure.invalid
    }
    address = snapshotAddress
    self.version = version
    legacyAddress = nil
  }

  public func sameRevision(as other: Self) -> Bool {
    address == other.address && version == other.version
  }
}

extension EncryptedOfflineFileIdentity {
  public var draftTarget: EncryptedDraftTarget { EncryptedDraftTarget(self) }
}

extension EncryptedDirectoryEntry {
  public var draftCacheName: String? {
    guard folder == nil, sessionEpoch != nil, (1...4_096).contains(id.count) else { return nil }
    let binding = EncryptedOfflineFileIdentity.draftBinding(scope: listedParent.scope, id: id)
    return SHA256.hash(data: binding).map { String(format: "%02x", $0) }.joined()
  }
}

/// Stores draft ciphertext separately from the evictable offline copy. Device
/// protection binds it to the exact vault file without losing drafts on refresh.
public enum EncryptedVaultDraftEnvelope {
  public enum Format: Sendable, Equatable {
    case offline, onlineText

    public var maximumPlaintextBytes: Int {
      switch self {
      case .offline: EncryptedOfflineFileEnvelope.maximumPlaintextBytes
      case .onlineText: 32 * 1_024 * 1_024
      }
    }

    public var maximumStoredBytes: Int {
      switch self {
      case .offline: EncryptedVaultDraftEnvelope.maximumStoredBytes
      case .onlineText:
        EncryptedOfflineFileEnvelope.maximumMediaStoredBytes
          + EncryptedVaultDraftEnvelope.metadataLength
      }
    }
  }

  public struct Draft: Sendable {
    public let id: UUID
    public let ciphertext: EncryptedFileCiphertext
    public let originalDigest: Data
    fileprivate let baseVersion: Data
    fileprivate let address: Data
    fileprivate let format: Format

    public func matches(_ current: EncryptedDraftTarget) -> Bool {
      address == current.address
        && baseVersion == current.version
    }
  }

  public enum Error: Swift.Error, Equatable {
    case invalidDraft, changed
  }

  private static let revisionLength = 36
  private static let digestLength = 32
  private static let metadataLength = revisionLength + 2 * digestLength
  public static let maximumStoredBytes =
    EncryptedOfflineFileEnvelope.maximumStoredBytes + metadataLength

  public static func ciphertext(
    _ bytes: Data, expectedPlaintextBytes: Int, format: Format = .offline
  ) throws -> EncryptedFileCiphertext {
    let ciphertext = EncryptedFileCiphertext(
      bytes: bytes, expectedPlaintextBytes: expectedPlaintextBytes)
    try validate(ciphertext, format: format)
    return ciphertext
  }

  public static func draft(
    _ ciphertext: EncryptedFileCiphertext, for identity: EncryptedDraftTarget,
    originalDigest: Data, previous: Draft?, format: Format = .offline
  ) throws -> Draft {
    try validate(ciphertext, format: format)
    guard originalDigest.count == digestLength,
      previous.map({ $0.address == identity.address && $0.format == format }) ?? true
    else { throw Error.invalidDraft }
    return Draft(
      id: UUID(), ciphertext: ciphertext,
      originalDigest: previous?.originalDigest ?? originalDigest,
      baseVersion: previous?.baseVersion ?? identity.version,
      address: identity.address, format: format)
  }

  public static func seal(
    _ draft: Draft, for identity: EncryptedDraftTarget, using key: SymmetricKey
  ) throws -> Data {
    try validate(draft.ciphertext, format: draft.format)
    guard key.bitCount == 256, draft.originalDigest.count == digestLength,
      draft.baseVersion.count == digestLength, draft.address == identity.address
    else { throw Error.invalidDraft }
    var payload = Data(draft.id.uuidString.utf8)
    payload.append(draft.baseVersion)
    payload.append(draft.originalDigest)
    payload.append(draft.ciphertext.bytes)
    let envelope = try AES.GCM.seal(
      payload, using: key, authenticating: binding(to: identity, format: draft.format))
    guard let bytes = envelope.combined, bytes.count <= draft.format.maximumStoredBytes else {
      throw Error.invalidDraft
    }
    return bytes
  }

  public static func open(
    _ envelope: Data, for identity: EncryptedDraftTarget, using key: SymmetricKey,
    format: Format = .offline
  ) throws -> Draft {
    guard key.bitCount == 256, envelope.count <= format.maximumStoredBytes else {
      throw Error.invalidDraft
    }
    let box = try AES.GCM.SealedBox(combined: envelope)
    let payload: Data
    do {
      payload = try AES.GCM.open(
        box, using: key, authenticating: binding(to: identity, format: format))
    } catch {
      // Pre-snapshot drafts used the live identity. Only a verified listing
      // can open those. The next explicit save writes the portable binding.
      guard format == .offline, let legacy = identity.legacyAddress else { throw error }
      let previous = Data("raiun-vault-text-draft-v1\u{0}".utf8) + legacy
      payload = try AES.GCM.open(box, using: key, authenticating: previous)
    }
    guard payload.count > metadataLength,
      let id = UUID(uuidString: String(decoding: payload.prefix(revisionLength), as: UTF8.self))
    else { throw Error.invalidDraft }
    let baseVersion = Data(payload.dropFirst(revisionLength).prefix(digestLength))
    let originalDigest = Data(payload.dropFirst(revisionLength + digestLength).prefix(digestLength))
    let bytes = Data(payload.dropFirst(metadataLength))
    let length = try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: Int64(bytes.count))
    let content = EncryptedFileCiphertext(bytes: bytes, expectedPlaintextBytes: Int(length))
    try validate(content, format: format)
    return Draft(
      id: id, ciphertext: content, originalDigest: originalDigest, baseVersion: baseVersion,
      address: identity.address, format: format)
  }

  private static func binding(to identity: EncryptedDraftTarget, format: Format) -> Data {
    let domain =
      format == .offline ? "raiun-vault-text-draft-v2" : "raiun-vault-online-text-draft-v1"
    return Data((domain + "\u{0}").utf8) + identity.address
  }

  private static func validate(_ ciphertext: EncryptedFileCiphertext, format: Format) throws {
    guard
      (1...format.maximumPlaintextBytes).contains(ciphertext.expectedPlaintextBytes),
      ciphertext.bytes.count <= EncryptedFile.maximumCiphertextBytes,
      try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: Int64(ciphertext.bytes.count))
        == Int64(ciphertext.expectedPlaintextBytes)
    else { throw Error.invalidDraft }
    _ = try RcloneCryptFileFraming.parseHeader(
      Data(ciphertext.bytes.prefix(RcloneCryptFileFraming.headerSize)))
  }
}

extension EncryptedOfflineFileIdentity {
  /// A snapshot entry can only be resolved by the exact authorized listing revision.
  var snapshotRevision: String {
    SHA256.hash(data: authenticatedData).map { String(format: "%02x", $0) }.joined()
  }

  func snapshotContent(_ bytes: Data) throws -> EncryptedFileCiphertext {
    let content = EncryptedFileCiphertext(
      bytes: bytes, expectedPlaintextBytes: expectedPlaintextBytes)
    try require(content)
    return content
  }
}
