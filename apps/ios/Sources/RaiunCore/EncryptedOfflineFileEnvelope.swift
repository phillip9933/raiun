import CryptoKit
import Foundation

/// A stable opaque name and a revision-bound authorization to retain one listed vault file.
/// The only public value is the opaque name; identity fields remain in memory for sealing.
public struct EncryptedOfflineFileIdentity: Sendable, Hashable {
  public let cacheName: String

  fileprivate let stableIdentity: Data
  fileprivate let authenticatedData: Data
  fileprivate let ciphertextBytes: Int
  fileprivate let expectedPlaintextBytes: Int

  /// Create this only from a file handle returned by the exact current vault listing.
  public init(
    file: EncryptedFile, in directory: EncryptedDirectory, account: CloudAccount,
    sessionEpoch: UUID
  ) throws {
    try file.scope.requireAccount(account)
    guard file.sessionEpoch == sessionEpoch,
      file.scope.hasSameIdentity(as: directory.scope),
      (1...4_096).contains(file.id.count),
      (1...1_024).contains(file.strongETag.utf8.count),
      (try? OpenCloudClient.strongETag(file.strongETag)) == file.strongETag,
      file.ciphertextBytes > 0,
      file.ciphertextBytes <= EncryptedOfflineFileEnvelope.maximumCiphertextBytes,
      file.expectedPlaintextBytes > 0,
      file.expectedPlaintextBytes <= EncryptedOfflineFileEnvelope.maximumPlaintextBytes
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
    RcloneCryptFileFraming.headerSize + 2 * RcloneCryptFileFraming.ciphertextBlockSize)
  public static let maximumPlaintextBytes = 131_072
  private static let aesGCMOverhead = 12 + 16

  /// Includes the largest allowed Rclone ciphertext and AES-GCM nonce/tag overhead.
  public static let maximumStoredBytes = maximumCiphertextBytes + aesGCMOverhead

  public static func seal(
    _ ciphertext: EncryptedFileCiphertext, for identity: EncryptedOfflineFileIdentity,
    using key: SymmetricKey
  ) throws -> Data {
    try identity.require(ciphertext)
    guard key.bitCount == 256 else { throw Error.invalidEnvelope }
    do {
      let box = try AES.GCM.seal(
        ciphertext.bytes, using: key, authenticating: identity.authenticatedData)
      guard let combined = box.combined, combined.count <= maximumStoredBytes else {
        throw Error.invalidEnvelope
      }
      return combined
    } catch let error as Error { throw error } catch { throw Error.invalidEnvelope }
  }

  public static func open(
    _ sealed: Data, for identity: EncryptedOfflineFileIdentity, using key: SymmetricKey
  ) throws -> EncryptedFileCiphertext {
    guard key.bitCount == 256, sealed.count <= maximumStoredBytes,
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
