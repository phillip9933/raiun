import CryptoKit
import Darwin
import Foundation

/// Stages version-bound ciphertext only. The caller must authenticate it before any publication.
public struct EncryptedVaultDownload: Sendable {
  public let plaintextBytes: Int64
  let parent: EncryptedDirectory
  let url: URL
  private let id: Data
  let epoch: UUID
  let ciphertextBytes: Int64
  private let etag: String

  public init(
    entry: EncryptedDirectoryEntry, in parent: EncryptedDirectory, sessionEpoch: UUID
  ) throws {
    let direct = parent.url.appendingPathComponent(entry.encodedName, isDirectory: false)
    guard entry.folder == nil, entry.sessionEpoch == sessionEpoch,
      entry.listedParent.sameVaultLocation(as: parent),
      EncryptedSpaceDirectoryClient.isEncodedName(entry.encodedName),
      entry.listedURL.absoluteString.utf8.elementsEqual(direct.absoluteString.utf8),
      let bytes = entry.ciphertextBytes, let tag = entry.strongETag, tag.utf8.count <= 1_024,
      (try? OpenCloudClient.strongETag(tag)) != nil
    else { throw EncryptedSpaceProofError.staleLocator }
    let plaintext = try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: bytes)
    // An empty rclone file has no authenticated block.
    guard (1...EncryptedCameraSelection.maximumBytes).contains(plaintext)
    else { throw FileDownloadError.invalidRequest }
    self.parent = parent
    url = direct
    id = entry.id
    epoch = sessionEpoch
    ciphertextBytes = bytes
    plaintextBytes = plaintext
    etag = tag
  }

  public func receive(
    to file: URL, checkpoint: URL? = nil, account: CloudAccount, credential: AccessCredential,
    progress: @escaping @Sendable (Int64, Int64) async throws -> Void = { _, _ in },
    requireSession: @escaping @Sendable () async throws -> Void
  ) async throws {
    try await receive(
      to: file, checkpoint: checkpoint, account: account, credential: credential,
      listing: EncryptedSpaceDirectoryClient(account: account),
      download: URLSessionFileDownloadTransport(), progress: progress,
      requireSession: requireSession)
  }

  /// Use this with the current vault proof to choose a private, locked checkpoint name.
  public func checkpointKey(proof: Data) throws -> String {
    guard !proof.isEmpty else { throw EncryptedSpaceProofError.staleLocator }
    let fields = [
      EncryptedOfflineFileIdentity.directoryFingerprint(parent, proof: proof), proof,
      Data(url.absoluteString.utf8), id, Data(etag.utf8), Data(String(ciphertextBytes).utf8),
    ]
    var binding = Data("raiun-vault-download-checkpoint-v1".utf8)
    for field in fields {
      var length = UInt64(field.count).bigEndian
      withUnsafeBytes(of: &length) { binding.append(contentsOf: $0) }
      binding.append(field)
    }
    return SHA256.hash(data: binding).map { String(format: "%02x", $0) }.joined()
  }

  func receive(
    to file: URL, checkpoint: URL? = nil, account: CloudAccount, credential: AccessCredential,
    listing: EncryptedSpaceDirectoryClient, download: any FileDownloadTransport,
    requireSpace: @escaping @Sendable (Int64, URL) throws -> Void =
      VaultTransferStorage.requireSpace(for:in:),
    progress: @escaping @Sendable (Int64, Int64) async throws -> Void = { _, _ in },
    requireSession: @escaping @Sendable () async throws -> Void
  ) async throws {
    try Task.checkCancellation()
    try parent.scope.requireAccount(account)
    try parent.scope.requireResource(
      url, policy: EndpointPolicy(server: account.server), allowRoot: false)
    try await requireSession()
    try await recheck(listing, credential: credential, requireSession: requireSession)
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue(etag, forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let stage = try VaultDownloadStage(
      file: file, checkpoint: checkpoint, expectedLength: ciphertextBytes,
      requireSpace: requireSpace)
    do {
      try await requireSession()
      let offset = await stage.offset
      if offset < ciphertextBytes {
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        try await download.receive(
          request,
          validate: { metadata in
            try await requireSession()
            let fullBody = try validate(metadata, offset: offset)
            try await stage.acceptResponse(restart: fullBody && offset > 0)
            try await progress(fullBody ? 0 : offset, ciphertextBytes)
          },
          consume: { bytes in
            try await requireSession()
            if let count = try await stage.append(bytes) {
              try await progress(count, ciphertextBytes)
            }
          })
      } else {
        try await stage.acceptResponse(restart: false)
        try await progress(offset, ciphertextBytes)
      }
      try await stage.seal()
      try await recheck(listing, credential: credential, requireSession: requireSession)
      try await requireSession()
      try await stage.finish()
    } catch {
      let restartBlocked = await stage.restartBlocked
      if checkpoint != nil, restartBlocked || Self.isInterruption(error) {
        try await stage.keepCheckpoint()
      } else {
        try await stage.discard()
      }
      if error is CancellationError || (error as? URLError)?.code == .cancelled {
        throw CancellationError()
      }
      throw error
    }
  }

  private func validate(_ metadata: FileDownloadMetadata, offset: Int64) throws -> Bool {
    guard metadata.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8)
    else { throw FileDownloadError.invalidResponse }
    if metadata.status != 206 {
      try FileDownloader.validate(
        metadata, source: url, expectedETag: etag, expectedLength: ciphertextBytes)
      return true
    }
    guard offset > 0,
      try metadata.header("Content-Range")
        == "bytes \(offset)-\(ciphertextBytes - 1)/\(ciphertextBytes)",
      try metadata.header("ETag")?.utf8.elementsEqual(etag.utf8) == true
    else { throw FileDownloadError.invalidResponse }
    if let coding = try metadata.header("Content-Encoding"), coding.lowercased() != "identity" {
      throw FileDownloadError.unexpectedEncoding
    }
    if let length = try metadata.header("Content-Length"),
      length != String(ciphertextBytes - offset)
    {
      throw FileDownloadError.sizeMismatch
    }
    return false
  }

  private static func isInterruption(_ error: Error) -> Bool {
    if error is CancellationError || (error as? CloudError) == .network { return true }
    guard let urlError = error as? URLError else { return false }
    switch urlError.code {
    case .cancelled, .timedOut, .networkConnectionLost, .notConnectedToInternet,
      .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
      return true
    default: return false
    }
  }

  private func recheck(
    _ listing: EncryptedSpaceDirectoryClient, credential: AccessCredential,
    requireSession: @escaping @Sendable () async throws -> Void
  ) async throws {
    let current = try await listing.children(
      of: parent, credential: credential, sessionEpoch: epoch,
      requireCompleteResponse: true, requireSession: requireSession)
    guard current.contains(where: matches) else { throw FileDownloadError.versionMismatch }
  }

  func matches(_ entry: EncryptedDirectoryEntry) -> Bool {
    entry.folder == nil && entry.id == id && entry.sessionEpoch == epoch
      && entry.listedParent.sameVaultLocation(as: parent)
      && entry.listedURL.absoluteString.utf8.elementsEqual(url.absoluteString.utf8)
      && entry.ciphertextBytes == ciphertextBytes
      && entry.strongETag?.utf8.elementsEqual(etag.utf8) == true
  }
}

/// Keeps an inode-bound partial separate from the caller's pathname until every check passes.
private actor VaultDownloadStage {
  private enum Phase { case awaitingResponse, restartBlocked, receiving, sealed, finished }
  private let directory: Int32
  private let parentPath: String
  private let destination: String
  private let partial: String
  private let handle: FileHandle
  private let inode: stat
  private let expectedLength: Int64
  private let requireSpace: @Sendable (Int64, URL) throws -> Void
  private var phase = Phase.awaitingResponse
  private var header = Data()
  private var received: Int64 = 0
  var offset: Int64 { received }
  var restartBlocked: Bool { phase == .restartBlocked }

  init(
    file: URL, checkpoint: URL?, expectedLength: Int64,
    requireSpace: @escaping @Sendable (Int64, URL) throws -> Void
  ) throws {
    try Task.checkCancellation()
    let leaf = file.lastPathComponent
    let parent = file.deletingLastPathComponent()
    guard Self.isFile(file) else { throw FileDownloadError.localStorage }
    let partial: String
    if let checkpoint {
      guard Self.isFile(checkpoint),
        checkpoint.deletingLastPathComponent().path.utf8.elementsEqual(parent.path.utf8),
        !checkpoint.lastPathComponent.utf8.elementsEqual(leaf.utf8)
      else { throw FileDownloadError.localStorage }
      partial = checkpoint.lastPathComponent
    } else {
      partial = ".raiun-vault-download-\(UUID().uuidString)"
    }
    let directory = try Self.openParent(parent)
    var releaseDirectory = true
    defer { if releaseDirectory { _ = Darwin.close(directory) } }
    var info = stat()
    guard fstatat(directory, leaf, &info, AT_SYMLINK_NOFOLLOW) != 0
    else { throw FileDownloadError.destinationExists }
    guard errno == ENOENT else { throw FileDownloadError.localStorage }
    let opened = try Self.openPartial(
      directory: directory, parent: parent, name: partial, reuse: checkpoint != nil,
      expectedLength: expectedLength, requireSpace: requireSpace)
    releaseDirectory = false
    self.directory = directory
    parentPath = parent.path
    destination = leaf
    self.partial = partial
    handle = opened.handle
    inode = opened.inode
    header = opened.header
    received = Int64(opened.inode.st_size)
    self.expectedLength = expectedLength
    self.requireSpace = requireSpace
  }

  deinit { _ = Darwin.close(directory) }

  private static func isFile(_ file: URL) -> Bool {
    let leaf = file.lastPathComponent
    return file.isFileURL && !file.hasDirectoryPath && !leaf.isEmpty && leaf != "." && leaf != ".."
      && !leaf.utf8.contains(0) && !leaf.contains("/")
  }

  private static func openPartial(
    directory: Int32, parent: URL, name: String, reuse: Bool, expectedLength: Int64,
    requireSpace: @Sendable (Int64, URL) throws -> Void
  ) throws -> (handle: FileHandle, inode: stat, header: Data) {
    let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    let create = openat(directory, name, flags | O_CREAT | O_EXCL, 0o600)
    var descriptor = create
    if create < 0, reuse, errno == EEXIST {
      descriptor = openat(directory, name, flags)
    }
    guard descriptor >= 0 else { throw FileDownloadError.localStorage }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG,
      info.st_mode & 0o7777 == 0o600, info.st_uid == getuid(),
      (0...expectedLength).contains(Int64(info.st_size))
    else { throw FileDownloadError.localStorage }
    do {
      #if os(iOS)
        let path = parent.appendingPathComponent(name).path
        if create >= 0 {
          try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete], ofItemAtPath: path)
        }
        guard try hasCompleteProtection(path) else { throw FileDownloadError.localStorage }
      #endif
      let count = Int(min(Int64(info.st_size), Int64(RcloneCryptFileFraming.headerSize)))
      let header = count == 0 ? Data() : (try handle.read(upToCount: count) ?? Data())
      guard header.count == count else { throw FileDownloadError.sizeMismatch }
      guard RcloneCryptFileFraming.isHeaderPrefix(header) else {
        try removePartial(directory: directory, name: name, expected: info)
        throw FileDownloadError.invalidResponse
      }
      let remaining = expectedLength - Int64(info.st_size)
      if remaining > 0 { try requireSpace(remaining, parent) }
      try handle.seek(toOffset: UInt64(info.st_size))
      return (handle, info, header)
    } catch {
      if create >= 0 { try removePartial(directory: directory, name: name, expected: info) }
      throw error
    }
  }

  #if os(iOS)
    private static func hasCompleteProtection(_ path: String) throws -> Bool {
      let attributes = try FileManager.default.attributesOfItem(atPath: path)
      let protection = attributes[.protectionKey]
      return protection as? FileProtectionType == .complete
        || protection as? String == FileProtectionType.complete.rawValue
    }
  #endif

  private static func openParent(_ url: URL) throws -> Int32 {
    let directory = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { throw FileDownloadError.localStorage }
    do {
      var info = stat()
      guard fstat(directory, &info) == 0, info.st_mode & 0o7777 == 0o700,
        info.st_uid == getuid()
      else { throw FileDownloadError.localStorage }
      #if os(iOS)
        guard try hasCompleteProtection(url.path)
        else { throw FileDownloadError.localStorage }
      #endif
      return directory
    } catch {
      _ = Darwin.close(directory)
      throw FileDownloadError.localStorage
    }
  }

  func acceptResponse(restart: Bool) throws {
    try Task.checkCancellation()
    guard phase == .awaitingResponse else { throw FileDownloadError.invalidResponse }
    if restart {
      guard try currentPartial().st_size == received else { throw FileDownloadError.localStorage }
      do {
        // Truncation releases the checkpoint. Check the additional space before losing it.
        try requireSpace(
          expectedLength - received, URL(fileURLWithPath: parentPath, isDirectory: true))
      } catch {
        phase = .restartBlocked
        throw FileDownloadError.localStorage
      }
      try Task.checkCancellation()
      do {
        try handle.truncate(atOffset: 0)
        try handle.seek(toOffset: 0)
      } catch { throw FileDownloadError.localStorage }
      received = 0
      header = Data()
    }
    phase = .receiving
  }

  func append(_ bytes: Data) throws -> Int64? {
    try Task.checkCancellation()
    guard phase == .receiving else { throw FileDownloadError.invalidResponse }
    guard bytes.count <= 65_536, Int64(bytes.count) <= expectedLength - received
    else { throw FileDownloadError.sizeMismatch }
    if header.count < RcloneCryptFileFraming.headerSize {
      header.append(contentsOf: bytes.prefix(RcloneCryptFileFraming.headerSize - header.count))
      guard RcloneCryptFileFraming.isHeaderPrefix(header) else {
        throw FileDownloadError.invalidResponse
      }
    }
    do { try handle.write(contentsOf: bytes) } catch { throw FileDownloadError.localStorage }
    // Keep the UI off the per-chunk path. Completion of this phase still
    // requires a fresh listing and authentication of the complete file.
    let unit: Int64 = 1_048_576
    let previous = received
    received += Int64(bytes.count)
    return received == expectedLength || received / unit != previous / unit ? received : nil
  }

  func seal() throws {
    try Task.checkCancellation()
    guard phase == .receiving else { throw FileDownloadError.invalidResponse }
    guard received == expectedLength, header.count == RcloneCryptFileFraming.headerSize
    else { throw FileDownloadError.sizeMismatch }
    guard try currentPartial().st_size == expectedLength else {
      throw FileDownloadError.sizeMismatch
    }
    do {
      try handle.synchronize()
      try handle.close()
    } catch { throw FileDownloadError.localStorage }
    phase = .sealed
  }

  func finish() throws {
    try Task.checkCancellation()
    guard phase == .sealed, try currentPartial().st_size == expectedLength
    else { throw FileDownloadError.localStorage }
    var current = stat()
    var opened = stat()
    guard lstat(parentPath, &current) == 0, fstat(directory, &opened) == 0,
      current.st_dev == opened.st_dev, current.st_ino == opened.st_ino,
      current.st_mode & 0o7777 == 0o700, current.st_uid == getuid()
    else { throw FileDownloadError.localStorage }
    guard renameatx_np(directory, partial, directory, destination, UInt32(RENAME_EXCL)) == 0
    else {
      throw errno == EEXIST ? FileDownloadError.destinationExists : FileDownloadError.localStorage
    }
    phase = .finished
  }

  func discard() throws {
    guard phase != .finished else { return }
    if phase != .sealed { try? handle.close() }
    try Self.removePartial(directory: directory, name: partial, expected: inode)
    phase = .finished
  }

  func keepCheckpoint() throws {
    guard received > 0 else {
      try discard()
      return
    }
    guard phase != .finished, try currentPartial().st_size == received
    else { throw FileDownloadError.localStorage }
    if phase != .sealed {
      do {
        try handle.synchronize()
        try handle.close()
      } catch { throw FileDownloadError.localStorage }
    }
    phase = .finished
  }

  private func currentPartial() throws -> stat {
    var current = stat()
    guard fstatat(directory, partial, &current, AT_SYMLINK_NOFOLLOW) == 0,
      Self.matches(current, inode)
    else { throw FileDownloadError.localStorage }
    return current
  }

  private static func removePartial(directory: Int32, name: String, expected: stat) throws {
    var current = stat()
    if fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) != 0 {
      guard errno == ENOENT else { throw FileDownloadError.cleanupFailed }
      return
    }
    guard matches(current, expected), unlinkat(directory, name, 0) == 0
    else { throw FileDownloadError.cleanupFailed }
  }

  private static func matches(_ left: stat, _ right: stat) -> Bool {
    left.st_dev == right.st_dev && left.st_ino == right.st_ino
      && left.st_mode & S_IFMT == S_IFREG && left.st_nlink == 1
  }
}
