import Foundation

public enum TextDraftError: Error, Equatable, LocalizedError, Sendable {
  case changed, invalidScope, invalidRecord, localStorage

  public var errorDescription: String? {
    switch self {
    case .changed: "This draft changed. Reopen the editor to use the current draft."
    case .invalidScope: "A draft is unavailable for this file."
    case .invalidRecord: "The saved draft could not be read safely."
    case .localStorage: "The draft could not be saved. Check device storage and unlock Raiun."
    }
  }
}

/// An exact ordinary-file identity. A local draft remains separate from server authority.
public struct TextDraftScope: Sendable {
  let accountID: String
  let server: URL
  let space: CloudSpace
  let item: CloudItem

  public init(account: CloudAccount, space: CloudSpace, item: CloudItem) throws {
    guard UUID(uuidString: account.id) != nil, !item.isFolder, !item.isEncryptedBoundary,
      Self.validID(space.id), Self.validID(item.id), item.url.absoluteString.utf8.count <= 16_384,
      account.server.absoluteString.utf8.count <= 16_384
    else { throw TextDraftError.invalidScope }
    do {
      try EndpointPolicy(server: account.server).resource(
        item.url, in: space.davRoot, allowRoot: false)
    } catch { throw TextDraftError.invalidScope }
    accountID = account.id
    server = account.server
    self.space = space
    self.item = item
  }

  private static func validID(_ value: String) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && value.utf8.count <= 4_096
      && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }
}

public struct SavedTextDraft: Sendable {
  public let revision: UUID
  public let baseETag: String
  public let originalURL: URL
  public let text: String
  public let hasUTF8BOM: Bool
}

/// Scope for the protected draft of an existing ordinary OpenCloud Note.
public struct CloudNoteDraftScope: Sendable {
  fileprivate let file: TextDraftScope

  public init(account: CloudAccount, space: CloudSpace, item: CloudItem) throws {
    _ = try VersionedCloudNote.sourceVersion(item)
    guard SpaceMembersParser.validText(space.rootItemID, maximum: 4_096) else {
      throw TextDraftError.invalidScope
    }
    file = try TextDraftScope(account: account, space: space, item: item)
  }
}

public struct SavedCloudNoteDraft: Sendable {
  public let revision: UUID
  public let baseETag: String
  public let originalURL: URL
  public let encodedBytes: Data
  fileprivate let itemID: String

  public func matchesBase(of note: VersionedCloudNote) -> Bool {
    itemID.utf8.elementsEqual(note.item.id.utf8)
      && baseETag.utf8.elementsEqual(note.baseETag.utf8)
      && originalURL.absoluteString.utf8.elementsEqual(note.item.url.absoluteString.utf8)
  }
}

/// Store only in Raiun's existing private, backup-excluded Library. The account
/// owner must cancel/drain editors before journaled account cleanup.
@MainActor
public final class TextDraftStore {
  private static let maximumRecordBytes = 6 * TextEditorDocument.maximumBytes + 48 * 1_024
  private let disk: ProtectedTextDraftDisk

  private enum Kind: String {
    case text = "text-drafts-"
    case cloudNote = "cloud-note-drafts-"
  }

  private struct Record: Codable {
    let version: Int
    let revision: UUID
    let accountID: String
    let server: URL
    let spaceID: String
    let itemID: String
    let originalURL: URL
    let baseETag: String
    let text: String
    let hasUTF8BOM: Bool

    var draft: SavedTextDraft {
      SavedTextDraft(
        revision: revision, baseETag: baseETag, originalURL: originalURL, text: text,
        hasUTF8BOM: hasUTF8BOM)
    }
  }

  public init(library: URL) {
    disk = ProtectedTextDraftDisk(library: library)
  }

  public func load(_ scope: TextDraftScope) throws -> SavedTextDraft? {
    try loadRecord(scope, kind: .text)?.draft
  }

  public func loadCloudNote(_ scope: CloudNoteDraftScope) throws -> SavedCloudNoteDraft? {
    try loadRecord(scope.file, kind: .cloudNote).map(noteDraft)
  }

  private func loadRecord(_ scope: TextDraftScope, kind: Kind) throws -> Record? {
    let directory = try accountDirectory(scope.accountID, kind: kind)
    guard try disk.exists(directory, isDirectory: true) else { return nil }
    let file = leaf(scope, kind: kind, in: directory)
    guard try disk.exists(file, isDirectory: false) else { return nil }
    do {
      let handle = try FileHandle(forReadingFrom: file)
      defer { try? handle.close() }
      guard let data = try handle.read(upToCount: Self.maximumRecordBytes + 1),
        data.count <= Self.maximumRecordBytes
      else { throw TextDraftError.invalidRecord }
      let record = try JSONDecoder().decode(Record.self, from: data)
      try validate(record, scope: scope, kind: kind)
      return record
    } catch let error as TextDraftError { throw error } catch {
      throw TextDraftError.invalidRecord
    }
  }

  /// Use the revision returned by load/write. A stale editor cannot overwrite a
  /// draft saved by another window, even when the server version is the same.
  @discardableResult
  public func save(
    _ document: TextEditorDocument, in scope: TextDraftScope, expectedRevision: UUID?
  ) throws -> SavedTextDraft {
    let current = try load(scope)
    guard current?.revision == expectedRevision else { throw TextDraftError.changed }
    guard document.hasChanges, document.item == scope.item,
      same(document.item.id, scope.item.id),
      same(document.item.url.absoluteString, scope.item.url.absoluteString),
      scope.item.etag.map({ same($0, document.baseETag) }) == true
    else { throw TextDraftError.invalidScope }
    let record = Record(
      version: 1, revision: UUID(), accountID: scope.accountID, server: scope.server,
      spaceID: scope.space.id, itemID: scope.item.id, originalURL: scope.item.url,
      baseETag: document.baseETag, text: document.text, hasUTF8BOM: document.hasUTF8BOM)
    try write(record, scope: scope, kind: .text)
    return record.draft
  }

  @discardableResult
  public func saveCloudNote(
    _ document: VersionedCloudNote, in scope: CloudNoteDraftScope, expectedRevision: UUID?
  ) throws -> SavedCloudNoteDraft {
    let scope = scope.file
    let current = try loadRecord(scope, kind: .cloudNote)
    guard current?.revision == expectedRevision else { throw TextDraftError.changed }
    if let current,
      !same(current.baseETag, document.baseETag)
        || !same(current.originalURL.absoluteString, document.item.url.absoluteString)
    {
      // An older draft remains recoverable. It cannot be replaced by a new editing base.
      throw TextDraftError.changed
    }
    return try writeCloudNote(document, scope: scope)
  }

  /// The caller has separately reviewed the exact draft alongside the newly read server note.
  @discardableResult
  public func rebaseCloudNote(
    _ document: VersionedCloudNote, in scope: CloudNoteDraftScope, expectedRevision: UUID
  ) throws -> SavedCloudNoteDraft {
    let scope = scope.file
    guard let current = try loadRecord(scope, kind: .cloudNote),
      current.revision == expectedRevision,
      !same(current.baseETag, document.baseETag),
      same(current.originalURL.absoluteString, document.item.url.absoluteString),
      Data(current.text.utf8) == document.encodedBytes
    else { throw TextDraftError.changed }
    return try writeCloudNote(document, scope: scope)
  }

  private func writeCloudNote(_ document: VersionedCloudNote, scope: TextDraftScope) throws
    -> SavedCloudNoteDraft
  {
    guard document.hasChanges, document.item == scope.item,
      same(document.item.id, scope.item.id), same(document.item.name, scope.item.name),
      same(document.item.url.absoluteString, scope.item.url.absoluteString),
      scope.item.etag.map({ same($0, document.baseETag) }) == true
    else { throw TextDraftError.invalidScope }
    let record = Record(
      version: 1, revision: UUID(), accountID: scope.accountID, server: scope.server,
      spaceID: scope.space.id, itemID: scope.item.id, originalURL: scope.item.url,
      baseETag: document.baseETag, text: try VersionedCloudNote.decode(document.encodedBytes),
      hasUTF8BOM: false)
    try write(record, scope: scope, kind: .cloudNote)
    return noteDraft(record)
  }

  public func discard(_ scope: TextDraftScope, expectedRevision: UUID) throws {
    try discardRecord(scope, kind: .text, expectedRevision: expectedRevision)
  }

  public func discardCloudNote(_ scope: CloudNoteDraftScope, expectedRevision: UUID) throws {
    try discardRecord(scope.file, kind: .cloudNote, expectedRevision: expectedRevision)
  }

  private func discardRecord(
    _ scope: TextDraftScope, kind: Kind, expectedRevision: UUID
  ) throws {
    guard let current = try loadRecord(scope, kind: kind) else { return }
    guard current.revision == expectedRevision else { throw TextDraftError.changed }
    try disk.remove(leaf(scope, kind: kind, in: accountDirectory(scope.accountID, kind: kind)))
  }

  /// Account removal retries this idempotently through the existing journal.
  public func removeAccount(_ accountID: String) throws {
    try disk.removeAccount(accountID, prefix: Kind.text.rawValue)
    try disk.removeAccount(accountID, prefix: Kind.cloudNote.rawValue)
    try NewTextDraftStore(library: disk.library).removeAccount(accountID)
  }

  private func write(_ record: Record, scope: TextDraftScope, kind: Kind) throws {
    try validate(record, scope: scope, kind: kind)
    let directory = try accountDirectory(scope.accountID, kind: kind)
    do {
      try disk.createDirectory(directory)
      let bytes = try JSONEncoder().encode(record)
      guard bytes.count <= Self.maximumRecordBytes else { throw TextDraftError.invalidRecord }
      try disk.write(bytes, to: leaf(scope, kind: kind, in: directory))
    } catch let error as TextDraftError { throw error } catch { throw TextDraftError.localStorage }
  }

  private func noteDraft(_ record: Record) -> SavedCloudNoteDraft {
    SavedCloudNoteDraft(
      revision: record.revision, baseETag: record.baseETag, originalURL: record.originalURL,
      encodedBytes: Data(record.text.utf8), itemID: record.itemID)
  }

  private func accountDirectory(_ accountID: String, kind: Kind) throws -> URL {
    try disk.accountDirectory(accountID, prefix: kind.rawValue)
  }

  private func leaf(_ scope: TextDraftScope, kind: Kind, in directory: URL) -> URL {
    var components = [scope.server.absoluteString, scope.space.id, scope.item.id]
    if kind == .cloudNote {
      components.append(contentsOf: [scope.space.rootItemID, scope.space.davRoot.absoluteString])
    }
    let identity = components.joined(separator: "\0")
    return directory.appendingPathComponent(disk.digest(identity) + ".json")
  }

  private func validate(_ record: Record, scope: TextDraftScope, kind: Kind) throws {
    guard record.version == 1, same(record.accountID, scope.accountID),
      same(record.server.absoluteString, scope.server.absoluteString),
      same(record.spaceID, scope.space.id),
      same(record.itemID, scope.item.id), record.originalURL.absoluteString.utf8.count <= 16_384,
      record.text.utf8.count + (record.hasUTF8BOM ? 3 : 0) <= TextEditorDocument.maximumBytes
    else { throw TextDraftError.invalidRecord }
    do {
      _ = try OpenCloudClient.strongETag(record.baseETag)
      try EndpointPolicy(server: scope.server).resource(
        record.originalURL, in: scope.space.davRoot, allowRoot: false)
      switch kind {
      case .text:
        try TextEditorDocument.validateText(record.text)
      case .cloudNote:
        guard !record.hasUTF8BOM,
          VersionedCloudNote.hasNoteExtension(record.originalURL.lastPathComponent)
        else { throw TextDraftError.invalidRecord }
        _ = try VersionedCloudNote.decode(Data(record.text.utf8))
      }
    } catch { throw TextDraftError.invalidRecord }
  }

  private func same(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }
}
