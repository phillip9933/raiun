import Darwin
import Foundation

public struct PreviewReservation: Sendable {
  public let id: UUID
  public let accountID: String
  public let destination: URL
  public let length: Int64
  let root: URL
  let directoryIdentity: PreviewFileIdentity
}

public struct PreparedPreviewFile: Sendable {
  public var id: UUID { reservation.id }
  public var accountID: String { reservation.accountID }
  public var length: Int64 { reservation.length }
  let reservation: PreviewReservation
  let identity: PreviewFileIdentity
}

public struct PreviewCleanupResult: Equatable, Sendable {
  public let removed: Int
  /// Call again before claiming cleanup complete; a full last batch can return true.
  public let more: Bool
}

public enum PreviewFilesError: Error, Equatable, Sendable, LocalizedError {
  case invalidPath, invalidFile, fileChanged, sizeLimit, accountRemoved, storage
  public var errorDescription: String? {
    switch self {
    case .sizeLimit: "This file exceeds the 100 MiB preview limit."
    case .accountRemoved: "This account was removed. Its preview is no longer available."
    case .fileChanged: "The temporary preview changed. Close it and try again."
    default:
      "The temporary preview could not be opened or removed. Unlock your device and try again."
    }
  }
}

/// Temporary bytes only: no Offline inventory, credentials or server metadata.
/// Root is an existing private Library parent. Serialize all calls and keep a
/// prepared file immutable until actual viewer dismissal. Each reservation is
/// for one download attempt; use FileDownloader, then finish before presenting.
/// Startup/orphan cleanup requires no active leases. Removal requires durable
/// account-journal intent plus cancellation/await of all work, including dismissal.
/// Private ownership is required; checks do not defeat hostile concurrent writers.
public struct PreviewFiles: Sendable {
  public static let maximumBytes: Int64 = 100 * 1_024 * 1_024
  private let disk: PreviewFilesDisk

  public init(root: URL) throws { disk = try PreviewFilesDisk(root: root) }

  public func reserve(accountID: String, name: String, expectedLength: Int64) throws
    -> PreviewReservation
  {
    try Task.checkCancellation()
    guard expectedLength >= 0, expectedLength <= Self.maximumBytes else {
      throw PreviewFilesError.sizeLimit
    }
    guard name.utf8.count <= 4_096 else { throw PreviewFilesError.invalidPath }
    try EndpointPolicy.validateName(name)
    let candidate = (name as NSString).pathExtension.lowercased()
    let safe =
      !candidate.isEmpty && candidate.utf8.count <= 16
      && candidate.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
    let leaf = "content." + (safe ? candidate : "data")
    return try disk.withAccount(accountID) { account in
      guard try !disk.removed(in: account.descriptor) else {
        throw PreviewFilesError.accountRemoved
      }
      let id = UUID()
      let directoryName = id.uuidString.lowercased()
      guard Darwin.mkdirat(account.descriptor, directoryName, mode_t(0o700)) == 0 else {
        throw PreviewFilesError.storage
      }
      let session = try disk.directory(
        directoryName, in: account.descriptor, parentURL: account.url, create: true)
      defer { Darwin.close(session.descriptor) }
      return PreviewReservation(
        id: id, accountID: accountID, destination: session.url.appendingPathComponent(leaf),
        length: expectedLength, root: disk.root, directoryIdentity: session.identity)
    }
  }

  public func finish(_ reservation: PreviewReservation) throws -> PreparedPreviewFile {
    try Task.checkCancellation()
    return try withSession(reservation, allowRemoved: false) { session in
      guard let session else { throw PreviewFilesError.invalidFile }
      let listing = try disk.names(in: session.descriptor, maximum: 1)
      guard !listing.more, listing.values == [reservation.destination.lastPathComponent] else {
        throw PreviewFilesError.invalidFile
      }
      let identity = try disk.fileIdentity(
        reservation.destination.lastPathComponent, in: session.descriptor,
        secureAt: reservation.destination)
      guard identity.length == reservation.length else { throw PreviewFilesError.invalidFile }
      try disk.sync(session.descriptor)
      try Task.checkCancellation()
      return PreparedPreviewFile(reservation: reservation, identity: identity)
    }
  }

  public func fileURL(for file: PreparedPreviewFile) throws -> URL {
    try Task.checkCancellation()
    return try withSession(file.reservation, allowRemoved: false) { session in
      guard let session else { throw PreviewFilesError.invalidFile }
      guard
        try disk.fileIdentity(
          file.reservation.destination.lastPathComponent, in: session.descriptor) == file.identity
      else {
        throw PreviewFilesError.fileChanged
      }
      return file.reservation.destination
    }
  }

  /// Use after successful preparation. Refuses replacement or mutation before deleting bytes.
  /// A missing session is already discarded. Cleanup deliberately ignores task cancellation.
  public func discard(_ file: PreparedPreviewFile) throws {
    try discard(file.reservation, expectedIdentity: file.identity)
  }

  /// Use after a stopped/failed download, only after its writer has returned.
  /// Deletes only recognized leaves in this exact privately owned session directory.
  public func discard(_ reservation: PreviewReservation) throws {
    try discard(reservation, expectedIdentity: nil)
  }

  public func cleanupOrphans(accountID: String, maximumSessions: Int = 128) throws
    -> PreviewCleanupResult
  {
    guard (1...128).contains(maximumSessions) else { throw PreviewFilesError.invalidPath }
    return try disk.withAccount(accountID) { account in
      _ = try disk.removed(in: account.descriptor)
      return try cleanup(account, maximumSessions: maximumSessions)
    }
  }

  /// Only after durable journal intent. Marker precedes bounded deletion; late
  /// reserve/finish/read reject it after restart. Repeat while more is true.
  public func removeAccount(accountID: String) throws -> PreviewCleanupResult {
    try disk.withAccount(accountID) { account in
      try disk.markRemoved(account)
      return try cleanup(account, maximumSessions: 128)
    }
  }

  private func withSession<T>(
    _ reservation: PreviewReservation, allowRemoved: Bool,
    _ body: (PreviewDirectory?) throws -> T
  ) throws -> T {
    guard reservation.root.path.utf8.elementsEqual(disk.root.path.utf8),
      reservation.length >= 0, reservation.length <= Self.maximumBytes,
      PreviewFilesDisk.payloadName(reservation.destination.lastPathComponent)
    else { throw PreviewFilesError.invalidPath }
    return try disk.withAccount(reservation.accountID) { account in
      if try disk.removed(in: account.descriptor), !allowRemoved {
        throw PreviewFilesError.accountRemoved
      }
      let name = reservation.id.uuidString.lowercased()
      let expected = account.url.appendingPathComponent(name, isDirectory: true)
        .appendingPathComponent(reservation.destination.lastPathComponent)
      guard reservation.destination.absoluteString.utf8.elementsEqual(expected.absoluteString.utf8)
      else {
        throw PreviewFilesError.invalidPath
      }
      guard try disk.information(name, in: account.descriptor) != nil else { return try body(nil) }
      let session = try disk.directory(
        name, in: account.descriptor, parentURL: account.url, create: false)
      defer { Darwin.close(session.descriptor) }
      guard session.identity.sameDirectory(reservation.directoryIdentity) else {
        throw PreviewFilesError.fileChanged
      }
      return try body(session)
    }
  }

  private func discard(_ reservation: PreviewReservation, expectedIdentity: PreviewFileIdentity?)
    throws
  {
    try withSession(reservation, allowRemoved: true) { session in
      guard let session else { return }
      try disk.clear(
        session, expectedName: reservation.destination.lastPathComponent,
        expectedIdentity: expectedIdentity)
      // The session descriptor stays open until after unlinking its parent name.
      try disk.withAccount(reservation.accountID) { account in
        try removeDirectory(
          reservation.id.uuidString.lowercased(), in: account, matching: session.identity)
      }
    }
  }

  private func cleanup(_ account: PreviewDirectory, maximumSessions: Int) throws
    -> PreviewCleanupResult
  {
    let listing = try disk.names(in: account.descriptor, maximum: maximumSessions, skipMarker: true)
    for name in listing.values {
      guard let id = UUID(uuidString: name), name == id.uuidString.lowercased() else {
        throw PreviewFilesError.invalidPath
      }
      let session = try disk.directory(
        name, in: account.descriptor, parentURL: account.url, create: false)
      defer { Darwin.close(session.descriptor) }
      try disk.clear(session)
      try removeDirectory(name, in: account, matching: session.identity)
    }
    return PreviewCleanupResult(removed: listing.values.count, more: listing.more)
  }

  private func removeDirectory(
    _ name: String, in account: PreviewDirectory, matching identity: PreviewFileIdentity
  ) throws {
    guard let named = try disk.information(name, in: account.descriptor),
      named.st_mode & S_IFMT == S_IFDIR,
      PreviewFileIdentity(named).sameDirectory(identity)
    else { throw PreviewFilesError.fileChanged }
    guard Darwin.unlinkat(account.descriptor, name, AT_REMOVEDIR) == 0 else {
      throw PreviewFilesError.storage
    }
    try disk.sync(account.descriptor)
  }
}
