import Foundation

/// A previously verified Personal root can give an offline draft provenance.
/// The cache carries no credential, write permission, or approval to upload.
@MainActor
public struct QuickNotePersonalOriginStore {
  private static let prefix = "quick-note-personal-"
  private static let maximumBytes = 48 * 1_024
  private let disk: ProtectedTextDraftDisk

  private struct Record: Codable {
    let version: Int
    let origin: NewTextDraftOrigin
  }

  public init(library: URL) {
    disk = ProtectedTextDraftDisk(library: library)
  }

  /// The caller verifies the authenticated Personal drive and its ordinary DAV root.
  public func origin(for space: CloudSpace, account: CloudAccount) throws -> NewTextDraftOrigin {
    guard space.isPersonal == true, space.isProject != true else {
      throw TextDraftError.invalidScope
    }
    return try NewTextDraftOrigin(
      account: account, space: space, folderID: space.rootItemID,
      folderURL: space.davRoot, folderName: space.name)
  }

  public func save(_ space: CloudSpace, account: CloudAccount) throws {
    let record = Record(version: 1, origin: try origin(for: space, account: account))
    let bytes = try JSONEncoder().encode(record)
    guard bytes.count <= Self.maximumBytes else { throw TextDraftError.invalidRecord }
    let directory = try disk.accountDirectory(account.id, prefix: Self.prefix)
    try disk.createDirectory(directory)
    let file = directory.appendingPathComponent("origin.json")
    _ = try disk.exists(file, isDirectory: false)
    try disk.write(bytes, to: file)
  }

  public func load(account: CloudAccount) throws -> NewTextDraftOrigin? {
    let directory = try disk.accountDirectory(account.id, prefix: Self.prefix)
    guard try disk.exists(directory, isDirectory: true) else { return nil }
    let file = directory.appendingPathComponent("origin.json")
    guard try disk.exists(file, isDirectory: false) else { return nil }
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    guard let bytes = try handle.read(upToCount: Self.maximumBytes + 1),
      bytes.count <= Self.maximumBytes
    else { throw TextDraftError.invalidRecord }
    let record = try JSONDecoder().decode(Record.self, from: bytes)
    try record.origin.validate(for: account)
    guard record.version == 1,
      record.origin.rootID.utf8.elementsEqual(record.origin.folderID.utf8),
      record.origin.rootURL.absoluteString.utf8.elementsEqual(
        record.origin.folderURL.absoluteString.utf8)
    else { throw TextDraftError.invalidRecord }
    return record.origin
  }

  public func removeAccount(_ accountID: String) throws {
    try disk.removeAccount(accountID, prefix: Self.prefix)
  }
}
