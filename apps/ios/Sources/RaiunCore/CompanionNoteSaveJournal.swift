import CryptoKit
import Foundation

/// Evidence for checking a single server-side create. It cannot replay a save.
public struct CompanionNoteSaveEvidence: Codable, Identifiable, Equatable, Sendable {
  public let id: UUID
  public let title: String
  private let digest: Data

  init(draft: CompanionNoteDraft) {
    id = draft.id
    title = draft.title
    digest = Self.fingerprint(
      id: id, title: title, category: draft.category, content: draft.content)
  }

  var isValid: Bool {
    digest.count == 32 && CompanionNoteDraft.isGeneratedTitle(title)
  }

  func verifies(_ note: CompanionNote) -> Bool {
    isValid && title.utf8.elementsEqual(note.summary.title.utf8)
      && digest
        == Self.fingerprint(
          id: id, title: note.summary.title, category: note.summary.category, content: note.content)
  }

  private static func fingerprint(id: UUID, title: String, category: String, content: String)
    -> Data
  {
    // Length-prefix exact UTF-8 fields. The unique attempt UUID salts the digest.
    var bytes = Data("raiun.companion-note-check.v1".utf8)
    bytes.append(contentsOf: id.uuidString.utf8)
    for field in [title, category, content] {
      let value = Data(field.utf8)
      var length = UInt64(value.count).bigEndian
      withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
      bytes.append(value)
    }
    return Data(SHA256.hash(data: bytes))
  }
}

@MainActor
public struct CompanionNoteSaveJournal {
  private static let prefix = "companion-note-save-"
  private static let maximumBytes = 16 * 1_024
  private let disk: ProtectedTextDraftDisk

  private struct Record: Codable {
    let version: Int
    let binding: Data
    let evidence: CompanionNoteSaveEvidence
  }

  public init(library: URL) {
    disk = ProtectedTextDraftDisk(library: library)
  }

  public func load(account: CloudAccount, signIn: String) throws -> CompanionNoteSaveEvidence? {
    let directory = try directory(account.id)
    guard try disk.exists(directory, isDirectory: true) else { return nil }
    let file = directory.appendingPathComponent("pending.json")
    guard try disk.exists(file, isDirectory: false) else { return nil }
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    guard let bytes = try handle.read(upToCount: Self.maximumBytes + 1),
      bytes.count <= Self.maximumBytes
    else { throw TextDraftError.invalidRecord }
    let record = try JSONDecoder().decode(Record.self, from: bytes)
    guard record.version == 1, record.binding == binding(account: account, signIn: signIn),
      record.evidence.isValid
    else { throw TextDraftError.invalidRecord }
    return record.evidence
  }

  /// Call immediately before handing the request to the write transport.
  public func begin(_ draft: CompanionNoteDraft, account: CloudAccount, signIn: String) throws {
    guard try load(account: account, signIn: signIn) == nil else {
      throw CompanionNotesError.saveUncertain
    }
    let record = Record(
      version: 1, binding: binding(account: account, signIn: signIn),
      evidence: CompanionNoteSaveEvidence(draft: draft))
    let bytes = try JSONEncoder().encode(record)
    guard record.evidence.isValid, bytes.count <= Self.maximumBytes else {
      throw TextDraftError.invalidScope
    }
    let directory = try directory(account.id)
    try disk.createDirectory(directory)
    try disk.write(bytes, to: directory.appendingPathComponent("pending.json"))
  }

  public func finishVerified(_ id: UUID, account: CloudAccount, signIn: String) throws {
    guard try load(account: account, signIn: signIn)?.id == id else { throw TextDraftError.changed }
    try disk.remove(directory(account.id).appendingPathComponent("pending.json"))
  }

  public func removeAccount(_ id: String) throws {
    try disk.removeAccount(id, prefix: Self.prefix)
  }

  private func binding(account: CloudAccount, signIn: String) -> Data {
    // The UUID and HTTPS URL cannot contain NUL. The sign-in value is the last field.
    let fields = [
      "raiun.companion-note-account.v1", account.id, account.server.absoluteString, signIn,
    ]
    return Data(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8)))
  }

  private func directory(_ id: String) throws -> URL {
    try disk.accountDirectory(id, prefix: Self.prefix)
  }
}
