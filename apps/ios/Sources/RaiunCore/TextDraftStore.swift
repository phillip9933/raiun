import CryptoKit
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

/// Store only in Raiun's existing private, backup-excluded Library. The account
/// owner must cancel/drain editors before journaled account cleanup.
@MainActor
public final class TextDraftStore {
  private static let maximumRecordBytes = 6 * TextEditorDocument.maximumBytes + 48 * 1_024
  private let library: URL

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
    self.library = library
  }

  public func load(_ scope: TextDraftScope) throws -> SavedTextDraft? {
    let directory = try accountDirectory(scope.accountID)
    guard try exists(directory, isDirectory: true) else { return nil }
    let file = leaf(scope, in: directory)
    guard try exists(file, isDirectory: false) else { return nil }
    do {
      let handle = try FileHandle(forReadingFrom: file)
      defer { try? handle.close() }
      guard let data = try handle.read(upToCount: Self.maximumRecordBytes + 1),
        data.count <= Self.maximumRecordBytes
      else { throw TextDraftError.invalidRecord }
      let record = try JSONDecoder().decode(Record.self, from: data)
      try validate(record, scope: scope)
      return record.draft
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
    try validate(record, scope: scope)
    let directory = try accountDirectory(scope.accountID)
    do {
      if try !exists(directory, isDirectory: true) {
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #if os(iOS)
          attributes[.protectionKey] = FileProtectionType.complete
        #endif
        try FileManager.default.createDirectory(
          at: directory, withIntermediateDirectories: false, attributes: attributes)
      }
      let bytes = try JSONEncoder().encode(record)
      guard bytes.count <= Self.maximumRecordBytes else { throw TextDraftError.invalidRecord }
      #if os(iOS)
        try bytes.write(
          to: leaf(scope, in: directory), options: [.atomic, .completeFileProtection])
      #else
        try bytes.write(to: leaf(scope, in: directory), options: [.atomic])
      #endif
      return record.draft
    } catch let error as TextDraftError { throw error } catch { throw TextDraftError.localStorage }
  }

  public func discard(_ scope: TextDraftScope, expectedRevision: UUID) throws {
    guard let current = try load(scope) else { return }
    guard current.revision == expectedRevision else { throw TextDraftError.changed }
    try remove(leaf(scope, in: accountDirectory(scope.accountID)))
  }

  /// Account removal retries this idempotently through the existing journal.
  public func removeAccount(_ accountID: String) throws {
    let directory = try accountDirectory(accountID)
    guard try exists(directory, isDirectory: true) else { return }
    try remove(directory)
  }

  private func accountDirectory(_ accountID: String) throws -> URL {
    guard UUID(uuidString: accountID) != nil, library.isFileURL, library.query == nil,
      library.fragment == nil
    else { throw TextDraftError.invalidScope }
    return library.appendingPathComponent("text-drafts-" + digest(accountID), isDirectory: true)
  }

  private func leaf(_ scope: TextDraftScope, in directory: URL) -> URL {
    let identity = [scope.server.absoluteString, scope.space.id, scope.item.id].joined(
      separator: "\0")
    return directory.appendingPathComponent(digest(identity) + ".json")
  }

  private func digest(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  private func validate(_ record: Record, scope: TextDraftScope) throws {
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
      try TextEditorDocument.validateText(record.text)
    } catch { throw TextDraftError.invalidRecord }
  }

  private func exists(_ url: URL, isDirectory: Bool) throws -> Bool {
    do {
      let values = try url.resourceValues(forKeys: [
        .isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey,
      ])
      guard values.isSymbolicLink == false,
        isDirectory ? values.isDirectory == true : values.isRegularFile == true
      else { throw TextDraftError.invalidRecord }
      return true
    } catch let error as CocoaError
      where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
    { return false } catch let error as TextDraftError { throw error } catch {
      throw TextDraftError.localStorage
    }
  }

  private func remove(_ url: URL) throws {
    do { try FileManager.default.removeItem(at: url) } catch let error as CocoaError
      where error.code == .fileNoSuchFile
    {
      // Retry after an already completed removal.
    } catch { throw TextDraftError.localStorage }
  }

  private func same(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }
}
