import CryptoKit
import Foundation

/// One complete foreground snapshot per unlocked vault. There is no plaintext
/// index. Offline approval grants access only to one saved generation.
public struct EncryptedFolderSnapshot: Sendable {
  public enum Failure: Error, Equatable {
    case changed, empty, unsupported, tooLarge, invalid
  }

  // DEV-LIMIT(IOS-020): hold one bounded set of verified ciphertext in memory.
  static let maximumFiles = 128
  static let maximumDirectories = 64
  static let maximumBytes = 8 * 1_024 * 1_024
  // The listing client admits at most 16 KiB per resource path.
  private static let maximumPathBytes = 16 * 1_024
  public static let maximumStoredBytes =
    maximumBytes + maximumFiles * maximumPathBytes + 128 * 1_024

  public struct Scope: Sendable, Equatable {
    fileprivate let binding: Data
    fileprivate let accountID: String
    private static let prefix = Data("raiun-vault-snapshot-v1\u{0}".utf8)

    fileprivate init(savedBinding: Data, accountID: String) throws {
      guard savedBinding.count == Self.prefix.count + 32, savedBinding.starts(with: Self.prefix)
      else { throw Failure.invalid }
      self.accountID = accountID
      binding = savedBinding
    }

    public func belongs(to id: String) -> Bool { accountID.utf8.elementsEqual(id.utf8) }
    public var cacheName: String {
      SHA256.hash(data: binding).map { String(format: "%02x", $0) }.joined()
    }

    public init(root: EncryptedDirectory, proof: Data, account: CloudAccount) throws {
      try root.scope.requireAccount(account)
      guard root.lineage.count == 1, !proof.isEmpty else { throw Failure.invalid }
      accountID = account.id
      binding = Self.prefix + EncryptedOfflineFileIdentity.directoryFingerprint(root, proof: proof)
    }
  }

  /// Only the current device-only Keychain item can supply this approval.
  /// The disk snapshot alone cannot authorize a disconnected unlock.
  public struct OfflineApproval: Sendable, Equatable {
    public static let maximumStoredBytes = 2_048

    private struct Record: Codable, Equatable, Sendable {
      let approvalID: UUID
      let generation: UUID
      let savedAt: Date
      let serverDigest: Data
      let scopeBinding: Data
      let proof: Data
    }

    public let scope: Scope
    private let record: Record
    public var generation: UUID { record.generation }
    public var savedAt: Date { record.savedAt }
    public var opaqueProof: Data { record.proof }

    public init(
      snapshot: EncryptedFolderSnapshot, root: EncryptedDirectory, proof: Data,
      account: CloudAccount, savedAt: Date = .now
    ) throws {
      guard (1...256).contains(proof.count), savedAt.timeIntervalSinceReferenceDate.isFinite,
        try Scope(root: root, proof: proof, account: account) == snapshot.scope
      else { throw Failure.changed }
      scope = snapshot.scope
      record = Record(
        approvalID: UUID(), generation: snapshot.generation, savedAt: savedAt,
        serverDigest: try Self.serverDigest(account), scopeBinding: snapshot.scope.binding,
        proof: proof)
    }

    private static func serverDigest(_ account: CloudAccount) throws -> Data {
      try EndpointPolicy.validate(account.server)
      guard !account.id.isEmpty else { throw Failure.invalid }
      return Data(SHA256.hash(data: Data(account.server.absoluteString.utf8)))
    }

    public func requireAccount(_ account: CloudAccount) throws {
      guard scope.belongs(to: account.id), try record.serverDigest == Self.serverDigest(account)
      else { throw Failure.changed }
    }

    public func requireSnapshot(_ snapshot: EncryptedFolderSnapshot) throws {
      guard scope == snapshot.scope, generation == snapshot.generation else {
        throw Failure.changed
      }
    }

    private static func binding(_ accountID: String) -> Data {
      Data("raiun-vault-offline-approval-v1\u{0}".utf8) + Data(accountID.utf8)
    }

    public func seal(using key: SymmetricKey) throws -> Data {
      guard key.bitCount == 256 else { throw Failure.invalid }
      let encoder = PropertyListEncoder()
      encoder.outputFormat = .binary
      let box = try AES.GCM.seal(
        encoder.encode(record), using: key, authenticating: Self.binding(scope.accountID))
      guard let bytes = box.combined, bytes.count <= Self.maximumStoredBytes else {
        throw Failure.invalid
      }
      return bytes
    }

    public init(opening bytes: Data, accountID: String, using key: SymmetricKey) throws {
      guard key.bitCount == 256, !accountID.isEmpty, bytes.count <= Self.maximumStoredBytes else {
        throw Failure.invalid
      }
      let payload = try AES.GCM.open(
        AES.GCM.SealedBox(combined: bytes), using: key, authenticating: Self.binding(accountID))
      let decoded = try PropertyListDecoder().decode(Record.self, from: payload)
      guard decoded.serverDigest.count == 32, (1...256).contains(decoded.proof.count),
        decoded.savedAt.timeIntervalSinceReferenceDate.isFinite
      else { throw Failure.invalid }
      scope = try Scope(savedBinding: decoded.scopeBinding, accountID: accountID)
      record = decoded
    }
  }

  /// Local display only. This value carries no request URL or write authority.
  public struct Entry: Sendable {
    public let encodedPath: [String]
    fileprivate let generation: UUID
    fileprivate let revision: String
  }

  private struct StoredFile: Codable, Sendable {
    let path: String
    let bytes: Data

    var components: [String] {
      path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    }

    var isValid: Bool {
      guard (1...maximumPathBytes).contains(path.utf8.count),
        (1...EncryptedOfflineFileEnvelope.maximumCiphertextBytes).contains(bytes.count)
      else { return false }
      let parts = components
      return (1...32).contains(parts.count)
        && parts.allSatisfy(EncryptedSpaceDirectoryClient.isEncodedName)
    }
  }

  private struct Manifest: Codable, Sendable {
    let generation: UUID
    let files: [String: StoredFile]
  }

  private let manifest: Manifest
  public let scope: Scope
  public var generation: UUID { manifest.generation }
  public var count: Int { manifest.files.count }

  public var entries: [Entry] {
    manifest.files.map {
      Entry(encodedPath: $0.value.components, generation: generation, revision: $0.key)
    }
  }

  public func content(for entry: Entry) throws -> EncryptedFileCiphertext {
    guard generation == entry.generation, let stored = manifest.files[entry.revision],
      stored.components == entry.encodedPath
    else { throw Failure.changed }
    let length = try RcloneCryptFileFraming.plaintextSize(
      forCiphertextSize: Int64(stored.bytes.count))
    return try EncryptedVaultDraftEnvelope.ciphertext(
      stored.bytes, expectedPlaintextBytes: Int(length))
  }

  public func content(for identity: EncryptedOfflineFileIdentity) throws -> EncryptedFileCiphertext?
  {
    guard let bytes = manifest.files[identity.snapshotRevision]?.bytes else { return nil }
    return try identity.snapshotContent(bytes)
  }

  public func seal(using key: SymmetricKey) throws -> Data {
    guard key.bitCount == 256 else { throw Failure.invalid }
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let payload = try encoder.encode(manifest)
    let box = try AES.GCM.seal(payload, using: key, authenticating: scope.binding)
    guard let bytes = box.combined, bytes.count <= Self.maximumStoredBytes else {
      throw Failure.tooLarge
    }
    return bytes
  }

  public static func open(_ bytes: Data, in scope: Scope, using key: SymmetricKey) throws -> Self {
    guard key.bitCount == 256, bytes.count <= maximumStoredBytes else { throw Failure.invalid }
    let box = try AES.GCM.SealedBox(combined: bytes)
    let payload = try AES.GCM.open(box, using: key, authenticating: scope.binding)
    let manifest = try PropertyListDecoder().decode(Manifest.self, from: payload)
    guard (1...maximumFiles).contains(manifest.files.count),
      manifest.files.allSatisfy({ $0.key.utf8.count == 64 && $0.value.isValid }),
      Set(manifest.files.values.map { $0.path.lowercased() }).count == manifest.files.count,
      manifest.files.values.reduce(0, { $0 + $1.bytes.count }) <= maximumBytes
    else { throw Failure.invalid }
    return Self(manifest: manifest, scope: scope)
  }

  private struct Member {
    let directory: EncryptedDirectory
    let file: EncryptedFile
    let identity: EncryptedOfflineFileIdentity
  }

  private struct Inventory {
    var files: [Member] = []
    var folders = Set<Data>()

    func matches(_ other: Self) -> Bool {
      folders == other.folders && Set(files.map(\.identity)) == Set(other.files.map(\.identity))
    }
  }

  /// The caller reopens the complete route before each pass, verifies names
  /// and authenticates every file with the current unlocked codec.
  @MainActor
  public static func capture(
    root: EncryptedDirectory, proof: Data, account: CloudAccount, epoch: UUID,
    requireAccess: @MainActor () throws -> Void,
    resolve: @MainActor () async throws -> EncryptedDirectory,
    list: @MainActor (EncryptedDirectory) async throws -> [EncryptedDirectoryEntry],
    validateName: @MainActor (EncryptedDirectoryEntry) async throws -> Void,
    readAuthenticated: @MainActor (EncryptedFile, EncryptedDirectory) async throws ->
      EncryptedFileCiphertext,
    progress: @MainActor (Int, Int) -> Void
  ) async throws -> Self {
    func check() throws {
      try Task.checkCancellation()
      try requireAccess()
    }
    try check()
    let scope = try Scope(root: root, proof: proof, account: account)

    func inventory() async throws -> Inventory {
      try check()
      let start = try await resolve()
      try check()
      guard start.scope.hasSameIdentity(as: root.scope), start.lineage.starts(with: root.lineage)
      else { throw Failure.changed }
      var result = Inventory()
      var identifiers = Set(start.lineage)
      var queue = [start]
      var next = 0
      var bytes = 0
      while next < queue.count {
        try check()
        let directory = queue[next]
        next += 1
        result.folders.insert(
          EncryptedOfflineFileIdentity.directoryFingerprint(directory, proof: proof))
        let entries = try await list(directory)
        try check()
        for entry in entries {
          try check()
          guard identifiers.insert(entry.id).inserted else { throw Failure.changed }
          try await validateName(entry)
          try check()
          if let child = entry.folder {
            guard queue.count < maximumDirectories else { throw Failure.tooLarge }
            guard child.scope.hasSameIdentity(as: root.scope),
              child.lineage == directory.lineage + [entry.id]
            else { throw Failure.changed }
            queue.append(child)
          } else {
            guard let file = entry.file, file.id == entry.id else { throw Failure.unsupported }
            let identity = try EncryptedOfflineFileIdentity(
              file: file, in: directory, account: account, sessionEpoch: epoch)
            bytes += file.ciphertextBytes
            guard result.files.count < maximumFiles, bytes <= maximumBytes else {
              throw Failure.tooLarge
            }
            result.files.append(Member(directory: directory, file: file, identity: identity))
          }
        }
      }
      return result
    }

    let first = try await inventory()
    guard !first.files.isEmpty else { throw Failure.empty }
    var files: [String: StoredFile] = [:]
    progress(0, first.files.count)
    for member in first.files {
      try check()
      let verified = try await readAuthenticated(member.file, member.directory)
      try check()
      let content = try member.identity.snapshotContent(verified.bytes)
      guard content.expectedPlaintextBytes == verified.expectedPlaintextBytes else {
        throw Failure.changed
      }
      let path = member.file.url.pathComponents.dropFirst(root.url.pathComponents.count)
        .joined(separator: "/")
      let stored = StoredFile(path: path, bytes: content.bytes)
      guard stored.isValid else { throw Failure.invalid }
      files[member.identity.snapshotRevision] = stored
      progress(files.count, first.files.count)
    }
    let second = try await inventory()
    try check()
    guard first.matches(second), files.count == first.files.count else { throw Failure.changed }
    return Self(manifest: Manifest(generation: UUID(), files: files), scope: scope)
  }
}
