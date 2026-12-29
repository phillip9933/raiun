import Darwin
import Foundation

public enum NewTextDraftKind: String, Codable, Equatable, Sendable {
  case plainText
  case markdown
  case openCloudNote

  public init?(copyingTextNamed filename: String) {
    switch (filename as NSString).pathExtension.lowercased() {
    case "txt": self = .plainText
    case "md", "markdown": self = .markdown
    default: return nil
    }
  }

  fileprivate var fileExtension: String {
    switch self {
    case .plainText: "txt"
    case .markdown: "md"
    case .openCloudNote: "ocnote"
    }
  }
}

public struct NewNotePublicationMarker: Codable, Equatable, Sendable {
  public let attemptID: UUID
  public let filename: String
  public let originalRevision: UUID
}

public typealias NewTextPublicationMarker = NewNotePublicationMarker

public struct NewTextDraftSummary: Identifiable, Sendable {
  public let id: UUID
  public let revision: UUID
  public let publicationGeneration: UUID?
  public let origin: NewTextDraftOrigin
  public let basename: String
  public let kind: NewTextDraftKind
  public let notePublication: NewNotePublicationMarker?
  public let textPublication: NewTextPublicationMarker?

  public var filename: String { basename + "." + kind.fileExtension }
}

public struct SavedNewTextDraft: Sendable {
  public let summary: NewTextDraftSummary
  public let body: Data
}

public struct NewTextDraftInventory: Sendable {
  public let drafts: [NewTextDraftSummary]
  /// Header, name, type or length failures. The store validates body text on open.
  public let unreadableCount: Int
}

public enum NewTextDraftError: Error, Equatable, Sendable {
  case invalidFilename, inventoryLimit
}

/// The caller must admit the account and unlocked scene before each operation.
/// Store within the existing private Library with backup exclusion.
@MainActor
public final class NewTextDraftStore {
  private static let prefix = "new-text-drafts-"
  private static let maximumHeaderBytes = 24 * 1_024
  static let maximumRecords = 128
  let disk: ProtectedTextDraftDisk

  private struct Header: Codable {
    var version: Int
    let id: UUID
    let revision: UUID
    var publicationGeneration: UUID?
    let origin: NewTextDraftOrigin
    let basename: String
    let bodyLength: Int
    // The legacy reader rejects version 2, so it cannot open note JSON as text.
    var kind: NewTextDraftKind?
    var notePublication: NewNotePublicationMarker?
    var textPublication: NewTextPublicationMarker?

    var publication: NewNotePublicationMarker? {
      get { summary.kind == .openCloudNote ? notePublication : textPublication }
      set {
        if summary.kind != .openCloudNote {
          textPublication = newValue
        } else {
          notePublication = newValue
        }
      }
    }

    var summary: NewTextDraftSummary {
      NewTextDraftSummary(
        id: id, revision: revision, publicationGeneration: publicationGeneration, origin: origin,
        basename: basename, kind: kind ?? .plainText,
        notePublication: notePublication, textPublication: textPublication)
    }

    var hasSupportedFormat: Bool {
      (version == 1 && kind == nil && notePublication == nil && textPublication == nil
        && publicationGeneration == nil)
        || (version == 2 && kind == .openCloudNote && textPublication == nil)
        || (version == 3 && kind == .plainText && notePublication == nil)
        || (version == 4 && kind == .markdown && notePublication == nil)
    }
  }

  public init(library: URL) {
    disk = ProtectedTextDraftDisk(library: library)
  }

  public static func noteCopyFilename(_ basename: String, differentFrom original: String) throws
    -> String
  {
    try copyFilename(basename, kind: .openCloudNote, differentFrom: original)
  }

  /// Use the same document rules for an in-memory handoff as for a local save.
  public static func handoffFilename(
    basename: String, body: Data, kind: NewTextDraftKind
  ) throws -> String {
    try validateBasename(basename, kind: kind)
    try validateBody(body, kind: kind)
    return basename + "." + kind.fileExtension
  }

  public static func copyFilename(
    _ basename: String, kind: NewTextDraftKind, differentFrom original: String
  ) throws -> String {
    try validateBasename(basename, kind: kind)
    let filename = basename + "." + kind.fileExtension
    let locale = Locale(identifier: "en_US_POSIX")
    let candidate = filename.precomposedStringWithCanonicalMapping
    let existing = original.precomposedStringWithCanonicalMapping
    guard candidate.compare(existing, options: .caseInsensitive, locale: locale) != .orderedSame
    else { throw NewTextDraftError.invalidFilename }
    return filename
  }

  public func createTextCopy(
    account: CloudAccount, origin: NewTextDraftOrigin, basename: String,
    document: TextEditorDocument
  ) throws -> SavedNewTextDraft {
    guard let kind = NewTextDraftKind(copyingTextNamed: document.item.name) else {
      throw TextEditorError.notEditable
    }
    _ = try Self.copyFilename(basename, kind: kind, differentFrom: document.item.name)
    return try create(
      account: account, origin: origin, basename: basename, body: document.encodedBytes, kind: kind)
  }

  public func list(account: CloudAccount) throws -> NewTextDraftInventory {
    let directory = try accountDirectory(account)
    var drafts: [NewTextDraftSummary] = []
    var unreadable = 0
    for name in try entryNames(in: directory, ignoring: Self.recoveryDirectoryName) {
      guard let id = UUID(uuidString: String(name.dropLast(6))),
        name == leafName(id)
      else {
        unreadable += 1
        continue
      }
      do {
        if let (header, _) = try read(id, in: directory, account: account, includeBody: false) {
          drafts.append(header.summary)
        } else {
          unreadable += 1
        }
      } catch TextDraftError.invalidRecord {
        unreadable += 1
      }
    }
    return NewTextDraftInventory(
      drafts: drafts.sorted { $0.id.uuidString < $1.id.uuidString }, unreadableCount: unreadable)
  }

  public func load(_ id: UUID, account: CloudAccount) throws -> SavedNewTextDraft? {
    try load(id, account: account, kind: .plainText)
  }

  public func loadNote(_ id: UUID, account: CloudAccount) throws -> SavedNewTextDraft? {
    try load(id, account: account, kind: .openCloudNote)
  }

  public func load(
    _ id: UUID, account: CloudAccount, kind: NewTextDraftKind
  ) throws -> SavedNewTextDraft? {
    guard
      let (header, body) = try read(
        id, in: accountDirectory(account), account: account, includeBody: true,
        expectedKind: kind)
    else { return nil }
    return SavedNewTextDraft(summary: header.summary, body: body)
  }

  public func create(
    account: CloudAccount, origin: NewTextDraftOrigin, basename: String, body: Data
  ) throws -> SavedNewTextDraft {
    try create(account: account, origin: origin, basename: basename, body: body, kind: .plainText)
  }

  public func createNote(
    account: CloudAccount, origin: NewTextDraftOrigin, basename: String, body: Data
  ) throws -> SavedNewTextDraft {
    try create(
      account: account, origin: origin, basename: basename, body: body, kind: .openCloudNote)
  }

  public func create(
    account: CloudAccount, origin: NewTextDraftOrigin, basename: String, body: Data,
    kind: NewTextDraftKind
  ) throws -> SavedNewTextDraft {
    try origin.validate(for: account)
    let directory = try accountDirectory(account)
    guard
      try entryNames(in: directory, ignoring: Self.recoveryDirectoryName).count
        < Self.maximumRecords
    else {
      throw NewTextDraftError.inventoryLimit
    }
    let id = UUID()
    guard try !disk.exists(file(id, in: directory), isDirectory: false) else {
      throw TextDraftError.changed
    }
    return try write(id, origin: origin, basename: basename, body: body, kind: kind, in: directory)
  }

  public func replace(
    _ id: UUID, account: CloudAccount, expectedRevision: UUID, basename: String, body: Data
  ) throws -> SavedNewTextDraft {
    try replace(
      id, account: account, expectedRevision: expectedRevision, basename: basename, body: body,
      kind: .plainText)
  }

  public func replaceNote(
    _ id: UUID, account: CloudAccount, expectedRevision: UUID, basename: String, body: Data
  ) throws -> SavedNewTextDraft {
    try replace(
      id, account: account, expectedRevision: expectedRevision, basename: basename, body: body,
      kind: .openCloudNote)
  }

  public func replace(
    _ id: UUID, account: CloudAccount, expectedRevision: UUID, basename: String, body: Data,
    kind: NewTextDraftKind
  ) throws -> SavedNewTextDraft {
    let directory = try accountDirectory(account)
    let (current, _) = try checkedRecord(
      id, in: directory, account: account, revision: expectedRevision, expectedKind: kind)
    return try write(
      id, origin: current.origin, basename: basename, body: body, kind: kind,
      notePublication: current.notePublication, textPublication: current.textPublication,
      publicationGeneration: current.publicationGeneration, in: directory)
  }

  /// Records the exact version that may be published before attempting a server write.
  public func beginNotePublication(
    _ id: UUID, account: CloudAccount, expectedRevision: UUID,
    expectedPublicationGeneration: UUID?
  ) throws -> NewNotePublicationMarker {
    try beginPublication(
      id, account: account, expectedRevision: expectedRevision,
      expectedPublicationGeneration: expectedPublicationGeneration, kind: .openCloudNote)
  }

  public func beginTextPublication(
    _ id: UUID, account: CloudAccount, expectedRevision: UUID,
    expectedPublicationGeneration: UUID?
  ) throws -> NewTextPublicationMarker {
    try beginPublication(
      id, account: account, expectedRevision: expectedRevision,
      expectedPublicationGeneration: expectedPublicationGeneration, kind: .plainText)
  }

  public func beginPublication(
    _ id: UUID, account: CloudAccount, expectedRevision: UUID,
    expectedPublicationGeneration: UUID?, kind: NewTextDraftKind
  ) throws -> NewTextPublicationMarker {
    let directory = try accountDirectory(account)
    let (current, body) = try checkedRecord(
      id, in: directory, account: account, revision: expectedRevision, expectedKind: kind)
    guard current.publication == nil,
      current.publicationGeneration == expectedPublicationGeneration
    else { throw TextDraftError.changed }
    let marker = NewNotePublicationMarker(
      attemptID: UUID(), filename: current.summary.filename, originalRevision: current.revision)
    var header = current
    if kind == .plainText {
      header.version = 3
      header.kind = .plainText
    }
    header.publicationGeneration = marker.attemptID
    header.publication = marker
    try persist(header, body: body, in: directory)
    return marker
  }

  /// The caller must have a known acknowledgement or explicitly reconcile the destination.
  public func clearNotePublication(
    _ id: UUID, account: CloudAccount, attemptID: UUID
  ) throws {
    try clearPublication(id, account: account, attemptID: attemptID, kind: .openCloudNote)
  }

  /// The caller must have a known acknowledgement or explicitly reconcile the destination.
  public func clearTextPublication(
    _ id: UUID, account: CloudAccount, attemptID: UUID
  ) throws {
    try clearPublication(id, account: account, attemptID: attemptID, kind: .plainText)
  }

  public func clearPublication(
    _ id: UUID, account: CloudAccount, attemptID: UUID, kind: NewTextDraftKind
  ) throws {
    let directory = try accountDirectory(account)
    guard
      let (current, body) = try read(
        id, in: directory, account: account, includeBody: true, expectedKind: kind),
      current.publication?.attemptID == attemptID
    else { throw TextDraftError.changed }
    var header = current
    header.publication = nil
    try persist(header, body: body, in: directory)
  }

  public func discard(_ id: UUID, account: CloudAccount, expectedRevision: UUID) throws {
    let directory = try accountDirectory(account)
    let (current, _) = try checkedRecord(
      id, in: directory, account: account, revision: expectedRevision)
    guard current.textPublication == nil else { throw TextDraftError.changed }
    try disk.remove(file(id, in: directory))
  }

  /// Account deletion retries this operation through the removal journal.
  public func removeAccount(_ accountID: String) throws {
    try disk.removeAccount(accountID, prefix: Self.prefix)
  }

  private func checkedRecord(
    _ id: UUID, in directory: URL, account: CloudAccount, revision: UUID,
    expectedKind: NewTextDraftKind? = nil
  ) throws -> (Header, Data) {
    guard
      let record = try read(
        id, in: directory, account: account, includeBody: true, expectedKind: expectedKind),
      record.0.revision == revision
    else { throw TextDraftError.changed }
    return record
  }

  func accountDirectory(_ account: CloudAccount) throws -> URL {
    let directory = try disk.accountDirectory(account.id, prefix: Self.prefix)
    guard account.server.absoluteString.utf8.count <= 4_096 else {
      throw TextDraftError.invalidScope
    }
    do { try EndpointPolicy.validate(account.server) } catch {
      throw TextDraftError.invalidScope
    }
    guard try disk.exists(disk.library, isDirectory: true) else {
      throw TextDraftError.localStorage
    }
    _ = try disk.exists(directory, isDirectory: true)
    return directory
  }

  private func leafName(_ id: UUID) -> String { id.uuidString.lowercased() + ".draft" }

  private func file(_ id: UUID, in directory: URL) -> URL {
    directory.appendingPathComponent(leafName(id), isDirectory: false)
  }

  func entryNames(in directory: URL, ignoring reserved: String? = nil) throws -> [String] {
    guard try disk.exists(directory, isDirectory: true) else { return [] }
    let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard descriptor >= 0 else { throw TextDraftError.localStorage }
    guard let stream = Darwin.fdopendir(descriptor) else {
      Darwin.close(descriptor)
      throw TextDraftError.localStorage
    }
    defer { Darwin.closedir(stream) }
    var names: [String] = []
    while true {
      errno = 0
      guard let entry = Darwin.readdir(stream) else {
        guard errno == 0 else { throw TextDraftError.localStorage }
        return names
      }
      let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
      let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
          String(validatingCString: $0)
        }
      }
      if name == "." || name == ".." || (reserved != nil && name == reserved) { continue }
      guard names.count < Self.maximumRecords else { throw NewTextDraftError.inventoryLimit }
      // Count invalid UTF-8 names as unreadable entries.
      names.append(name ?? "")
    }
  }

  private func read(
    _ id: UUID, in directory: URL, account: CloudAccount, includeBody: Bool,
    expectedKind: NewTextDraftKind? = nil
  ) throws -> (Header, Data)? {
    let path = file(id, in: directory)
    guard try disk.exists(path, isDirectory: false) else { return nil }
    let descriptor = Darwin.open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else {
      throw errno == ELOOP ? TextDraftError.invalidRecord : TextDraftError.localStorage
    }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard Darwin.fstat(descriptor, &info) == 0 else { throw TextDraftError.localStorage }
    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
      throw TextDraftError.invalidRecord
    }
    let length = try readExactly(4, from: handle).reduce(UInt32(0)) {
      ($0 << 8) | UInt32($1)
    }
    guard (1...Self.maximumHeaderBytes).contains(Int(length)) else {
      throw TextDraftError.invalidRecord
    }
    let bytes = try readExactly(Int(length), from: handle)
    let header: Header
    do {
      header = try JSONDecoder().decode(Header.self, from: bytes)
      try header.origin.validate(for: account)
      try Self.validateBasename(header.basename, kind: header.summary.kind)
      try Self.validatePublication(in: header)
    } catch { throw TextDraftError.invalidRecord }
    guard header.hasSupportedFormat, header.id == id,
      (0...TextEditorDocument.maximumBytes).contains(header.bodyLength),
      Int64(info.st_size) == Int64(4 + Int(length) + header.bodyLength)
    else { throw TextDraftError.invalidRecord }
    if let expectedKind, header.summary.kind != expectedKind { return nil }
    let body = includeBody ? try readExactly(header.bodyLength, from: handle) : Data()
    if includeBody {
      do { try Self.validateBody(body, kind: header.summary.kind) } catch {
        throw TextDraftError.invalidRecord
      }
    }
    return (header, body)
  }

  func readExactly(_ count: Int, from handle: FileHandle) throws -> Data {
    var result = Data()
    while result.count < count {
      let chunk: Data?
      do { chunk = try handle.read(upToCount: count - result.count) } catch {
        throw TextDraftError.localStorage
      }
      guard let chunk, !chunk.isEmpty else { throw TextDraftError.invalidRecord }
      result.append(chunk)
    }
    return result
  }

  private func write(
    _ id: UUID, origin: NewTextDraftOrigin, basename: String, body: Data,
    kind: NewTextDraftKind, notePublication: NewNotePublicationMarker? = nil,
    textPublication: NewTextPublicationMarker? = nil, publicationGeneration: UUID? = nil,
    in directory: URL
  ) throws -> SavedNewTextDraft {
    try Self.validateBasename(basename, kind: kind)
    try Self.validateBody(body, kind: kind)
    let legacyPlainText =
      kind == .plainText && textPublication == nil && publicationGeneration == nil
    let version: Int
    switch kind {
    case .plainText: version = legacyPlainText ? 1 : 3
    case .openCloudNote: version = 2
    case .markdown: version = 4
    }
    let header = Header(
      version: version,
      id: id, revision: UUID(), publicationGeneration: publicationGeneration, origin: origin,
      basename: basename, bodyLength: body.count,
      kind: legacyPlainText ? nil : kind,
      notePublication: notePublication, textPublication: textPublication)
    try persist(header, body: body, in: directory)
    return SavedNewTextDraft(summary: header.summary, body: body)
  }

  private func persist(_ header: Header, body: Data, in directory: URL) throws {
    do {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.withoutEscapingSlashes]
      let metadata = try encoder.encode(header)
      guard metadata.count <= Self.maximumHeaderBytes else { throw TextDraftError.invalidRecord }
      var length = UInt32(metadata.count).bigEndian
      var bytes = withUnsafeBytes(of: &length) { Data($0) }
      bytes.append(metadata)
      bytes.append(body)
      try disk.createDirectory(directory)
      try disk.write(bytes, to: file(header.id, in: directory))
    } catch let error as TextDraftError { throw error } catch { throw TextDraftError.localStorage }
  }

  private static func validatePublication(in header: Header) throws {
    guard let marker = header.publication else { return }
    let kind = header.summary.kind
    let suffix = "." + kind.fileExtension
    guard marker.filename.hasSuffix(suffix),
      marker.originalRevision != header.revision
        || marker.filename.utf8.elementsEqual(header.summary.filename.utf8)
    else { throw TextDraftError.invalidRecord }
    let basename = String(marker.filename.dropLast(suffix.count))
    try validateBasename(basename, kind: kind)
  }

  /// Interrupted edits can reopen as a *new* file. Keep the actual draft path
  /// intact and suggest a name the new-file editor accepts, without a second suffix.
  public static func recoveryBasename(for draft: ExistingDocumentDraftSummary) -> String {
    let stem = (draft.filename as NSString).deletingPathExtension
    let suggestion = stem.components(separatedBy: CharacterSet(charactersIn: ".%:?#"))
      .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    if (try? validateBasename(suggestion, kind: draft.kind)) != nil { return suggestion }
    return String(draft.id.uuidString.prefix(8))
  }

  private static func validateBasename(_ basename: String, kind: NewTextDraftKind) throws {
    let maximumBasenameBytes = 255 - 1 - kind.fileExtension.utf8.count
    guard basename.utf8.count <= maximumBasenameBytes, !basename.contains("."),
      !basename.contains("%"), !basename.contains(":"), !basename.contains("?"),
      !basename.contains("#")
    else { throw NewTextDraftError.invalidFilename }
    do { try EndpointPolicy.validateName(basename) } catch {
      throw NewTextDraftError.invalidFilename
    }
  }

  private static func validateBody(_ body: Data, kind: NewTextDraftKind) throws {
    guard body.count <= TextEditorDocument.maximumBytes else { throw TextEditorError.oversized }
    guard kind != .openCloudNote || !body.starts(with: [0xef, 0xbb, 0xbf]),
      let text = String(validating: body, as: UTF8.self), Data(text.utf8) == body
    else {
      throw TextEditorError.malformedUTF8
    }
    try TextEditorDocument.validateText(text)
  }
}
