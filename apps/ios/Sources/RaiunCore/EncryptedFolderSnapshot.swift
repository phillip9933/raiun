import CryptoKit
import Foundation

/// One complete foreground snapshot per unlocked vault. There is no plaintext
/// index. Offline approval grants access only to one saved generation.
public struct EncryptedFolderSnapshot: Sendable {
  public enum Failure: Error, Equatable {
    case changed, empty, unsupported, tooLarge, invalid
  }

  // DEV-LIMIT(IOS-020): bound one foreground capture and each in-memory media read.
  static let maximumFiles = 128
  static let maximumDirectories = 64
  static let maximumBytes = 512 * 1_024 * 1_024
  public static let maximumMediaCiphertextBytes = Int(EncryptedFile.maximumCiphertextBytes)
  private static let maximumLegacyBytes = 8 * 1_024 * 1_024
  // The listing client admits at most 16 KiB per resource path.
  private static let maximumPathBytes = 16 * 1_024
  public static let maximumStoredBytes =
    maximumLegacyBytes + maximumFiles * maximumPathBytes + 128 * 1_024
  private static let maximumManifestBytes = maximumStoredBytes - maximumLegacyBytes

  public typealias ReadMember = @Sendable (UUID, String, Int) throws -> Data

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
    public let supportsDraft: Bool
  }

  private struct StoredFile: Codable, Sendable {
    struct Member: Codable, Sendable {
      let ciphertextBytes: Int
      let digest: Data
    }

    let path: String
    // Version 1 snapshots kept their ciphertext inline.
    let bytes: Data?
    let member: Member?
    // Older manifests have no draft binding and remain previewable.
    let draftAddress: Data?
    let draftVersion: Data?

    var components: [String] {
      path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    }

    func validDraftBinding(revision: String) -> Bool {
      if draftAddress == nil && draftVersion == nil { return true }
      guard ciphertextBytes <= EncryptedOfflineFileEnvelope.maximumCiphertextBytes,
        let draftAddress, draftAddress.count == 32,
        let draftVersion, draftVersion.count == 32
      else { return false }
      return draftVersion.map { String(format: "%02x", $0) }.joined() == revision
    }

    var ciphertextBytes: Int { member?.ciphertextBytes ?? bytes?.count ?? 0 }

    func isValid(external: Bool) -> Bool {
      guard (1...maximumPathBytes).contains(path.utf8.count),
        (1...(external ? maximumMediaCiphertextBytes : maximumLegacyBytes)).contains(
          ciphertextBytes)
      else { return false }
      if external {
        guard bytes == nil, member?.digest.count == 32 else { return false }
      } else {
        guard member == nil, bytes != nil else { return false }
      }
      let parts = components
      return (1...32).contains(parts.count)
        && parts.allSatisfy(EncryptedSpaceDirectoryClient.isEncodedName)
    }

    func content(bytes: Data) throws -> EncryptedFileCiphertext {
      let length = try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: Int64(bytes.count))
      guard length > 0 else { throw Failure.invalid }
      _ = try RcloneCryptFileFraming.parseHeader(
        Data(bytes.prefix(RcloneCryptFileFraming.headerSize)))
      return EncryptedFileCiphertext(bytes: bytes, expectedPlaintextBytes: Int(length))
    }
  }

  private struct Manifest: Codable, Sendable {
    let version: Int?
    let generation: UUID
    let files: [String: StoredFile]
  }

  private let manifest: Manifest
  private let readMember: ReadMember?
  public let scope: Scope
  public var generation: UUID { manifest.generation }
  public var count: Int { manifest.files.count }

  public var entries: [Entry] {
    manifest.files.map {
      Entry(
        encodedPath: $0.value.components, generation: generation, revision: $0.key,
        supportsDraft: $0.value.draftAddress != nil)
    }
  }

  public func draftTarget(for entry: Entry) throws -> EncryptedDraftTarget {
    guard entry.generation == generation, let stored = manifest.files[entry.revision],
      stored.components == entry.encodedPath,
      let address = stored.draftAddress, let version = stored.draftVersion
    else { throw Failure.changed }
    return try EncryptedDraftTarget(snapshotAddress: address, version: version)
  }

  public func content(for entry: Entry) throws -> EncryptedFileCiphertext {
    guard generation == entry.generation, let stored = manifest.files[entry.revision],
      stored.components == entry.encodedPath
    else { throw Failure.changed }
    return try stored.content(bytes: verifiedBytes(stored, revision: entry.revision))
  }

  public func content(for identity: EncryptedOfflineFileIdentity) throws -> EncryptedFileCiphertext?
  {
    let revision = identity.snapshotRevision
    guard let stored = manifest.files[revision] else { return nil }
    return try identity.snapshotContent(verifiedBytes(stored, revision: revision))
  }

  private func verifiedBytes(_ stored: StoredFile, revision: String) throws -> Data {
    if let bytes = stored.bytes { return bytes }
    guard let member = stored.member, let readMember else { throw Failure.invalid }
    let bytes = try readMember(generation, revision, member.ciphertextBytes)
    guard bytes.count == member.ciphertextBytes, Data(SHA256.hash(data: bytes)) == member.digest
    else { throw Failure.changed }
    return bytes
  }

  public func contains(
    _ file: EncryptedFile, in directory: EncryptedDirectory,
    account: CloudAccount, sessionEpoch: UUID
  ) throws -> Bool {
    guard scope.belongs(to: account.id) else { throw Failure.changed }
    let identity = try Self.snapshotIdentity(
      file, in: directory, account: account, sessionEpoch: sessionEpoch)
    return manifest.files[identity.snapshotRevision] != nil
  }

  public func content(
    _ file: EncryptedFile, in directory: EncryptedDirectory,
    account: CloudAccount, sessionEpoch: UUID
  ) throws -> EncryptedFileCiphertext? {
    guard scope.belongs(to: account.id) else { throw Failure.changed }
    let identity = try Self.snapshotIdentity(
      file, in: directory, account: account, sessionEpoch: sessionEpoch)
    return try content(for: identity)
  }

  public func seal(using key: SymmetricKey) throws -> Data {
    guard key.bitCount == 256 else { throw Failure.invalid }
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let payload = try encoder.encode(manifest)
    let box = try AES.GCM.seal(payload, using: key, authenticating: scope.binding)
    let limit = manifest.version == nil ? Self.maximumStoredBytes : Self.maximumManifestBytes
    guard let bytes = box.combined, bytes.count <= limit else {
      throw Failure.tooLarge
    }
    return bytes
  }

  public static func open(
    _ bytes: Data, in scope: Scope, using key: SymmetricKey, readMember: ReadMember? = nil
  ) throws -> Self {
    guard key.bitCount == 256, bytes.count <= maximumStoredBytes else { throw Failure.invalid }
    let box = try AES.GCM.SealedBox(combined: bytes)
    let payload = try AES.GCM.open(box, using: key, authenticating: scope.binding)
    let manifest = try PropertyListDecoder().decode(Manifest.self, from: payload)
    let external = manifest.version == 2
    let maximum = external ? maximumBytes : maximumLegacyBytes
    guard
      manifest.version == nil
        || (external && bytes.count <= maximumManifestBytes && readMember != nil)
    else {
      throw Failure.invalid
    }
    guard (1...maximumFiles).contains(manifest.files.count),
      manifest.files.allSatisfy({
        $0.key.utf8.count == 64 && $0.key.utf8.allSatisfy(Self.isLowerHex)
          && $0.value.isValid(external: external) && $0.value.validDraftBinding(revision: $0.key)
      }),
      Set(manifest.files.values.map { $0.path.lowercased() }).count == manifest.files.count,
      manifest.files.values.reduce(0, { $0 + $1.ciphertextBytes }) <= maximum
    else { throw Failure.invalid }
    return Self(manifest: manifest, readMember: readMember, scope: scope)
  }

  private static func isLowerHex(_ byte: UInt8) -> Bool {
    (48...57).contains(byte) || (97...102).contains(byte)
  }

  private struct Member {
    let directory: EncryptedDirectory
    let file: EncryptedFile
    let identity: EncryptedOfflineFileIdentity
    let supportsDraft: Bool
  }

  private struct Inventory {
    var files: [Member] = []
    var folders = Set<Data>()

    func matches(_ other: Self) -> Bool {
      folders == other.folders && Set(files.map(\.identity)) == Set(other.files.map(\.identity))
    }
  }

  private static func snapshotIdentity(
    _ file: EncryptedFile, in directory: EncryptedDirectory, account: CloudAccount,
    sessionEpoch: UUID
  ) throws -> EncryptedOfflineFileIdentity {
    guard file.ciphertextBytes <= maximumMediaCiphertextBytes else { throw Failure.tooLarge }
    return try EncryptedOfflineFileIdentity(
      file: file, in: directory, account: account, sessionEpoch: sessionEpoch,
      maximumCiphertextBytes: maximumMediaCiphertextBytes)
  }

  /// The caller reopens the complete route before each pass, verifies names
  /// and authenticates every file with the current unlocked codec.
  @MainActor
  public static func capture(
    root: EncryptedDirectory, proof: Data, account: CloudAccount, epoch: UUID,
    only selectedFile: EncryptedFile? = nil, generation: UUID,
    requireAccess: @MainActor () throws -> Void,
    resolve: @MainActor () async throws -> EncryptedDirectory,
    list: @MainActor (EncryptedDirectory) async throws -> [EncryptedDirectoryEntry],
    decodeName: @MainActor (EncryptedDirectoryEntry) async throws -> String,
    readAuthenticated: @MainActor (EncryptedFile, EncryptedDirectory) async throws ->
      EncryptedFileCiphertext,
    writeMember: @MainActor (String, Data) throws -> Void,
    readMember: @escaping ReadMember,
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
      let requested = try selectedFile.map {
        try snapshotIdentity($0, in: start, account: account, sessionEpoch: epoch)
      }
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
          if let selectedFile {
            guard entry.id == selectedFile.id else { continue }
            guard entry.folder == nil else { throw Failure.changed }
          }
          let name = try await decodeName(entry)
          try check()
          if let child = entry.folder {
            guard queue.count < maximumDirectories else { throw Failure.tooLarge }
            guard child.scope.hasSameIdentity(as: root.scope),
              child.lineage == directory.lineage + [entry.id]
            else { throw Failure.changed }
            queue.append(child)
          } else {
            if EncryptedDirectoryEntry.supportsMediaPreview(named: name),
              (entry.ciphertextBytes ?? 0) > maximumMediaCiphertextBytes
            {
              throw requested == nil ? Failure.tooLarge : Failure.changed
            }
            let media = entry.onlineMediaFile(named: name)
            guard let file = media ?? entry.file,
              file.id == entry.id
            else {
              throw requested == nil ? Failure.unsupported : Failure.changed
            }
            let identity = try snapshotIdentity(
              file, in: directory, account: account, sessionEpoch: epoch)
            if let requested, identity != requested { throw Failure.changed }
            bytes += file.ciphertextBytes
            guard result.files.count < maximumFiles, bytes <= maximumBytes else {
              throw Failure.tooLarge
            }
            result.files.append(
              Member(
                directory: directory, file: file, identity: identity,
                supportsDraft: media == nil))
          }
        }
      }
      if requested != nil, result.files.count != 1 { throw Failure.changed }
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
      let target = member.supportsDraft ? member.identity.draftTarget : nil
      let stored = StoredFile(
        path: path, bytes: nil,
        member: StoredFile.Member(
          ciphertextBytes: content.bytes.count, digest: Data(SHA256.hash(data: content.bytes))),
        draftAddress: target?.address, draftVersion: target?.version)
      guard stored.isValid(external: true) else { throw Failure.invalid }
      let revision = member.identity.snapshotRevision
      guard files[revision] == nil else { throw Failure.changed }
      try writeMember(revision, content.bytes)
      files[revision] = stored
      progress(files.count, first.files.count)
    }
    let second = try await inventory()
    try check()
    guard first.matches(second), files.count == first.files.count else { throw Failure.changed }
    guard Set(files.values.map { $0.path.lowercased() }).count == files.count else {
      throw Failure.invalid
    }
    return Self(
      manifest: Manifest(version: 2, generation: generation, files: files),
      readMember: readMember, scope: scope)
  }
}
