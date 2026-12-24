import CryptoKit
import Foundation
import RaiunCore

/// One slot per original source and destination. Consent IDs deliberately do
/// not participate, so toggling the schedule cannot replay an uncertain PUT.
@MainActor
struct AutomaticBackupJournal {
  struct Slot: Sendable {
    fileprivate let key: String
    fileprivate let revision: String
    fileprivate let directory: URL
    fileprivate var url: URL { directory.appendingPathComponent(key) }
  }

  struct Attempt: Sendable {
    let id: UUID
    let filename: String
    fileprivate let slot: Slot
  }

  private struct Record: Codable {
    let key: String
    let revision: String
    let nonce: UUID
    let verified: Bool
  }

  enum Failure: Error { case invalidStorage, uncertain, changed }

  private let directory: URL
  private let files = FileManager.default

  init(library: URL, accountID: String) throws {
    guard library.isFileURL, UUID(uuidString: accountID) != nil else {
      throw Failure.invalidStorage
    }
    directory = library.appendingPathComponent(
      "BackupReceipts-" + Self.digest([accountID]), isDirectory: true)
    if let attributes = try attributes(directory) {
      guard attributes[.type] as? FileAttributeType == .typeDirectory else {
        throw Failure.invalidStorage
      }
    }
  }

  func removeAccount() throws {
    if try attributes(directory) != nil { try files.removeItem(at: directory) }
  }

  func slot(
    server: URL, spaceID: String, baseID: String, original: URL, source: [String],
    revision: [String]
  ) -> Slot {
    Slot(
      key: Self.digest([server.absoluteString, spaceID, baseID, original.absoluteString] + source),
      revision: Self.digest(revision), directory: directory)
  }

  private static func digest(_ fields: [String]) -> String {
    var data = Data()
    for field in fields {
      data.append(contentsOf: "\(field.utf8.count):".utf8)
      data.append(contentsOf: field.utf8)
    }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private func attributes(_ url: URL) throws -> [FileAttributeKey: Any]? {
    do { return try files.attributesOfItem(atPath: url.path) } catch let error as CocoaError
      where error.code == .fileReadNoSuchFile
      || error.code == .fileNoSuchFile
    {
      return nil
    }
  }

  private func record(_ slot: Slot) throws -> Record? {
    guard directory == slot.directory else { throw Failure.invalidStorage }
    guard let attributes = try attributes(slot.url) else { return nil }
    guard attributes[.type] as? FileAttributeType == .typeRegular,
      let size = attributes[.size] as? NSNumber, (1...512).contains(size.intValue)
    else { throw Failure.invalidStorage }
    let receipt = try JSONDecoder().decode(Record.self, from: Data(contentsOf: slot.url))
    guard receipt.key == slot.key else { throw Failure.invalidStorage }
    return receipt
  }

  func needsUpload(_ slot: Slot) throws -> Bool {
    guard let receipt = try record(slot) else { return true }
    guard receipt.verified else { throw Failure.uncertain }
    guard receipt.revision == slot.revision else { throw Failure.changed }
    return false
  }

  func plan(_ slot: Slot, original: String) throws -> Attempt {
    try OrdinaryFileCopyReader.validateName(original)
    let nonce = UUID()
    let suffix = "-" + nonce.uuidString.lowercased()
    let ext = (original as NSString).pathExtension
    let ending = ext.isEmpty ? "" : "." + ext
    var stem = original.dropLast(ending.count)
    while !stem.isEmpty && stem.utf8.count + suffix.utf8.count + ending.utf8.count > 255 {
      stem = stem.dropLast()
    }
    guard !stem.isEmpty else { throw CloudError.invalidName }
    let name = String(stem) + suffix + ending
    try OrdinaryFileCopyReader.validateName(name)
    return Attempt(id: nonce, filename: name, slot: slot)
  }

  /// A destination belongs to the whole sign-in, even if a different profile
  /// later targets the same path. Never treat mere presence as confirmation.
  func folderSlot(server: URL, spaceID: String, url: URL, parentID: String) -> Slot {
    Slot(
      key: "dir-" + Self.digest([server.absoluteString, spaceID] + url.pathComponents),
      revision: Self.digest([parentID]), directory: directory)
  }

  func checkFolder(_ slot: Slot, foundID: String?) throws {
    guard let old = try record(slot) else { return }
    guard old.verified else { throw Failure.uncertain }
    guard let foundID, old.revision == Self.digest([slot.revision, foundID]) else {
      throw Failure.changed
    }
  }

  func reserveFolder(_ slot: Slot, nonce: UUID) throws {
    try checkFolder(slot, foundID: nil)
    try reserve(slot, nonce: nonce)
  }

  func confirmFolder(_ slot: Slot, nonce: UUID, childID: String) throws {
    guard !childID.isEmpty else { throw Failure.changed }
    try confirm(slot, nonce: nonce, verifiedRevision: Self.digest([slot.revision, childID]))
  }

  func reserve(_ attempt: Attempt) throws {
    guard try needsUpload(attempt.slot) else { throw Failure.changed }
    try reserve(attempt.slot, nonce: attempt.id)
  }

  /// No suspension between exclusive creation and durable publication of the barrier.
  private func reserve(_ slot: Slot, nonce: UUID) throws {
    if try attributes(directory) == nil {
      try files.createDirectory(
        at: directory, withIntermediateDirectories: false,
        attributes: [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o700])
    }
    var url = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try url.setResourceValues(values)
    let receipt = Record(
      key: slot.key, revision: slot.revision, nonce: nonce, verified: false)
    try BackupReservation.create(JSONEncoder().encode(receipt), at: slot.url)
  }

  func confirm(_ attempt: Attempt) throws {
    try confirm(attempt.slot, nonce: attempt.id, verifiedRevision: attempt.slot.revision)
  }

  private func confirm(_ slot: Slot, nonce: UUID, verifiedRevision: String) throws {
    guard let old = try record(slot), old.nonce == nonce, !old.verified,
      old.revision == slot.revision
    else {
      throw Failure.changed
    }
    let receipt = Record(key: old.key, revision: verifiedRevision, nonce: old.nonce, verified: true)
    try JSONEncoder().encode(receipt).write(
      to: slot.url, options: [.atomic, .completeFileProtection])
  }
}
