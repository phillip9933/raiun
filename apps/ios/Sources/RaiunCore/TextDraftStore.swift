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

  public var encodedBytes: Data {
    var bytes = hasUTF8BOM ? Data([0xef, 0xbb, 0xbf]) : Data()
    bytes.append(contentsOf: text.utf8)
    return bytes
  }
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

public struct ExistingDocumentDraftSummary: Identifiable, Sendable, Equatable {
  public let id: UUID
  public let space: CloudSpace
  public let itemID: String
  public let originalURL: URL
  public let kind: NewTextDraftKind
  public let editedAt: Date
  public let transferID: String?

  public var filename: String { originalURL.lastPathComponent }
  public var folder: String { originalURL.deletingLastPathComponent().lastPathComponent }
}

/// Local editor input only. It never represents a newly verified cloud version.
public struct ResumedDocumentDraft: Sendable {
  public let summary: ExistingDocumentDraftSummary
  public let body: Data
  public let baseETag: String
  fileprivate let hasUTF8BOM: Bool
}

public struct ExistingDocumentDraftInventory: Sendable {
  public let drafts: [ExistingDocumentDraftSummary]
  public let hasSkippedRecords: Bool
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
    // Optional fields keep records from earlier builds readable.
    let savedSpace: CloudSpace?
    let editedAt: Date?
    var transferID: String? = nil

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
    let record = try readRecord(file)
    try validate(record, scope: scope, kind: kind)
    return record
  }

  private func readRecord(_ file: URL) throws -> Record {
    do {
      let handle = try FileHandle(forReadingFrom: file)
      defer { try? handle.close() }
      guard let data = try handle.read(upToCount: Self.maximumRecordBytes + 1),
        data.count <= Self.maximumRecordBytes
      else { throw TextDraftError.invalidRecord }
      return try JSONDecoder().decode(Record.self, from: data)
    } catch let error as TextDraftError { throw error } catch {
      throw TextDraftError.invalidRecord
    }
  }

  /// File names and timestamps are available only in the current ordinary account.
  /// Older records may need a Space from the current listing for their locator.
  public func inventory(account: CloudAccount, spaces: [CloudSpace]) throws
    -> ExistingDocumentDraftInventory
  {
    var drafts: [ExistingDocumentDraftSummary] = []
    var incomplete = false
    for kind in [Kind.text, .cloudNote] {
      let directory = try accountDirectory(account.id, kind: kind)
      guard try disk.exists(directory, isDirectory: true) else { continue }
      var readFailed = false
      let traversed = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
        options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants],
        errorHandler: { _, _ in
          readFailed = true
          return false
        })
      guard let traversed else { throw TextDraftError.localStorage }
      for (index, entry) in traversed.enumerated() {
        if index == 512 {
          incomplete = true
          break
        }
        guard let file = entry as? URL else {
          incomplete = true
          continue
        }
        do {
          drafts.append(
            try draftSummary(at: file, in: directory, kind: kind, account: account, spaces: spaces))
        } catch { incomplete = true }
      }
      incomplete = incomplete || readFailed
    }
    return ExistingDocumentDraftInventory(
      drafts: drafts.sorted { lhs, rhs in
        if lhs.editedAt != rhs.editedAt { return lhs.editedAt > rhs.editedAt }
        return lhs.id.uuidString < rhs.id.uuidString
      }, hasSkippedRecords: incomplete)
  }

  private func draftSummary(
    at file: URL, in directory: URL, kind: Kind, account: CloudAccount, spaces: [CloudSpace]
  ) throws -> ExistingDocumentDraftSummary {
    guard file.pathExtension == "json", try disk.exists(file, isDirectory: false) else {
      throw TextDraftError.invalidRecord
    }
    let record = try readRecord(file)
    let matches = spaces.filter { same($0.id, record.spaceID) }
    guard let space = record.savedSpace ?? (matches.count == 1 ? matches.first : nil) else {
      throw TextDraftError.invalidRecord
    }
    let item = CloudItem(
      id: record.itemID, name: record.originalURL.lastPathComponent, url: record.originalURL,
      isFolder: false, size: nil, modifiedAt: nil, etag: record.baseETag)
    let scope = try TextDraftScope(account: account, space: space, item: item)
    try validate(record, scope: scope, kind: kind)
    guard same(file.lastPathComponent, leaf(scope, kind: kind, in: directory).lastPathComponent)
    else { throw TextDraftError.invalidRecord }
    let editedAt =
      try record.editedAt ?? file.resourceValues(forKeys: [.contentModificationDateKey])
      .contentModificationDate ?? .distantPast
    return ExistingDocumentDraftSummary(
      id: record.revision, space: space, itemID: record.itemID, originalURL: record.originalURL,
      kind: kind == .cloudNote
        ? .openCloudNote : NewTextDraftKind(copyingTextNamed: item.name) ?? .plainText,
      editedAt: editedAt, transferID: record.transferID)
  }

  public func resume(_ summary: ExistingDocumentDraftSummary, account: CloudAccount) throws
    -> ResumedDocumentDraft
  {
    let (_, _, record) = try checkedDraft(summary, account: account)
    return ResumedDocumentDraft(
      summary: summary, body: Data(record.text.utf8), baseETag: record.baseETag,
      hasUTF8BOM: record.hasUTF8BOM)
  }

  /// Editing locally preserves the original server precondition and encoding.
  /// Never create a record if sign-out or another editor already removed it.
  public func saveResumed(
    _ draft: ResumedDocumentDraft, body: Data, account: CloudAccount
  ) throws -> ResumedDocumentDraft {
    let (scope, kind, current) = try checkedDraft(draft.summary, account: account)
    guard same(current.baseETag, draft.baseETag), current.hasUTF8BOM == draft.hasUTF8BOM,
      Data(current.text.utf8) == draft.body
    else { throw TextDraftError.changed }
    if body == draft.body { return draft }
    guard body.count + (current.hasUTF8BOM ? 3 : 0) <= TextEditorDocument.maximumBytes,
      let text = String(validating: body, as: UTF8.self)
    else { throw TextDraftError.invalidRecord }
    let updated = Record(
      version: current.version, revision: UUID(), accountID: current.accountID,
      server: current.server,
      spaceID: current.spaceID, itemID: current.itemID, originalURL: current.originalURL,
      baseETag: current.baseETag, text: text, hasUTF8BOM: current.hasUTF8BOM,
      savedSpace: scope.space, editedAt: .now, transferID: current.transferID)
    try write(updated, scope: scope, kind: kind)
    let summary = ExistingDocumentDraftSummary(
      id: updated.revision, space: scope.space, itemID: current.itemID,
      originalURL: current.originalURL, kind: draft.summary.kind,
      editedAt: updated.editedAt ?? .now, transferID: updated.transferID)
    return ResumedDocumentDraft(
      summary: summary, body: body, baseETag: current.baseETag, hasUTF8BOM: current.hasUTF8BOM)
  }

  private func checkedDraft(_ summary: ExistingDocumentDraftSummary, account: CloudAccount) throws
    -> (TextDraftScope, Kind, Record)
  {
    let item = CloudItem(
      id: summary.itemID, name: summary.filename, url: summary.originalURL,
      isFolder: false, size: nil, modifiedAt: nil, etag: nil)
    let scope = try TextDraftScope(account: account, space: summary.space, item: item)
    let kind: Kind = summary.kind == .openCloudNote ? .cloudNote : .text
    guard let record = try loadRecord(scope, kind: kind),
      record.revision == summary.id, record.transferID == summary.transferID,
      same(record.originalURL.absoluteString, summary.originalURL.absoluteString)
    else { throw TextDraftError.changed }
    return (scope, kind, record)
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
      baseETag: document.baseETag, text: document.text, hasUTF8BOM: document.hasUTF8BOM,
      savedSpace: scope.space, editedAt: .now)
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
      hasUTF8BOM: false, savedSpace: scope.space, editedAt: .now)
    try write(record, scope: scope, kind: .cloudNote)
    return noteDraft(record)
  }

  public func recordTransfer(_ id: String, in scope: TextDraftScope, revision: UUID) throws {
    try recordTransfer(id, in: scope, kind: .text, revision: revision)
  }

  public func recordNoteTransfer(_ id: String, in scope: CloudNoteDraftScope, revision: UUID)
    throws
  {
    try recordTransfer(id, in: scope.file, kind: .cloudNote, revision: revision)
  }

  private func recordTransfer(_ id: String, in scope: TextDraftScope, kind: Kind, revision: UUID)
    throws
  {
    guard UUID(uuidString: id) != nil, var record = try loadRecord(scope, kind: kind),
      record.revision == revision
    else { throw TextDraftError.changed }
    record.transferID = id
    try write(record, scope: scope, kind: kind)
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
    try QuickNotePersonalOriginStore(library: disk.library).removeAccount(accountID)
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
    if let space = record.savedSpace {
      guard same(space.id, scope.space.id), same(space.rootItemID, scope.space.rootItemID),
        same(space.davRoot.absoluteString, scope.space.davRoot.absoluteString),
        SpaceMembersParser.validText(space.rootItemID, maximum: 4_096),
        SpaceMembersParser.validText(space.name, maximum: 4_096),
        space.davRoot.absoluteString.utf8.count <= 16_384
      else { throw TextDraftError.invalidRecord }
    }
    if let id = record.transferID, UUID(uuidString: id) == nil {
      throw TextDraftError.invalidRecord
    }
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
