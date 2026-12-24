import Foundation
import Synchronization
import UniformTypeIdentifiers

public enum FolderBackupSourceError: Error, Equatable, Sendable, LocalizedError {
  case permission, stale, wrongAccount, invalidFolder, incompleteInventory, inventoryLimit
  case invalidBookmark
  case sourceChanged

  public var errorDescription: String? {
    switch self {
    case .permission:
      "Raiun could not access the backup folder. Choose it again in Files."
    case .stale:
      "The saved backup folder moved or its permission expired. Choose it again in Files."
    case .wrongAccount:
      "This backup folder belongs to another account."
    case .invalidFolder:
      "Choose a folder that Raiun can read."
    case .incompleteInventory:
      "Raiun could not check the whole backup folder. No files were queued."
    case .inventoryLimit:
      "This backup folder is too large to check at once. Choose a smaller folder."
    case .invalidBookmark:
      "The saved backup folder could not be opened."
    case .sourceChanged:
      "A backup file changed during preparation. Review the source folder again."
    }
  }
}

public struct FolderBackupFile: Equatable, Sendable {
  public let relativePath: [String]
  public let size: Int64
  public let lastModified: Date?
  public let contentType: String?

  init(relativePath: [String], size: Int64, lastModified: Date?, contentType: String? = nil) {
    self.relativePath = relativePath
    self.size = size
    self.lastModified = lastModified
    self.contentType = contentType
  }
}

public struct FolderBackupInventory: Sendable {
  public let files: [FolderBackupFile]
  public let excludedEntries: Int
  public let skippedSpecialEntries: Int
}

/// Wraps an iOS document-picker directory permission for one account. This
/// component inventories metadata during a foreground operation. The caller
/// owns the scene, uses protected storage for the serialized grant, and
/// rechecks admission before publishing results or reading any file bytes.
public struct FolderBackupSource: Codable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  static let maximumBookmarkBytes = 64 * 1_024
  static let maximumEntries = 10_000
  static let maximumDepth = 32
  private static let maximumInventoryPathBytes = 4 * 1_024 * 1_024
  private static let keys: Set<URLResourceKey> = [
    .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey, .isPackageKey,
    .fileSizeKey, .contentModificationDateKey, .contentTypeKey,
  ]
  private let version: Int
  private let accountID: String
  private let server: URL
  private let bookmark: Data

  public var description: String { "FolderBackupSource(<private>)" }
  public var debugDescription: String { description }

  public static func capture(_ directory: URL, account: CloudAccount) throws -> Self {
    try Task.checkCancellation()
    try validateAccount(account)
    guard directory.isFileURL, directory.startAccessingSecurityScopedResource() else {
      throw FolderBackupSourceError.permission
    }
    defer { directory.stopAccessingSecurityScopedResource() }
    do {
      try requireDirectory(directory)
      let bookmark = try directory.bookmarkData(
        options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
      guard validBookmark(bookmark) else { throw FolderBackupSourceError.invalidBookmark }
      try Task.checkCancellation()
      return FolderBackupSource(
        version: 1, accountID: account.id, server: account.server, bookmark: bookmark)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as FolderBackupSourceError {
      throw error
    } catch {
      throw FolderBackupSourceError.permission
    }
  }

  /// Run this synchronous provider-coordinated operation away from the UI.
  /// File records contain paths relative to the selected folder. A subsequent
  /// read needs a fresh coordinated grant and its own identity/content checks.
  public func inventory(
    account: CloudAccount, excluding: @escaping @Sendable ([String], Bool) throws -> Bool
  ) throws -> FolderBackupInventory {
    try withResolvedDirectory(account: account) { url in
      try Self.coordinatedRead(url, failure: .incompleteInventory) {
        try Self.scan($0, excluding: excluding)
      }
    }
  }

  func readFile(
    _ file: FolderBackupFile, account: CloudAccount,
    read: @escaping @Sendable (URL, URL) throws -> Void
  ) throws {
    guard (1...Self.maximumDepth).contains(file.relativePath.count), file.size >= 0 else {
      throw FolderBackupSourceError.sourceChanged
    }
    try file.relativePath.forEach(EndpointPolicy.validateName)
    try withResolvedDirectory(account: account) { root in
      let expected = file.relativePath.reduce(root) { url, name in
        url.appendingPathComponent(name, isDirectory: false)
      }
      try Self.coordinatedRead(expected, failure: .sourceChanged) { coordinated in
        guard
          expected.standardizedFileURL.path.utf8.elementsEqual(
            coordinated.standardizedFileURL.path.utf8)
        else { throw FolderBackupSourceError.sourceChanged }
        try read(root, coordinated)
      }
    }
  }

  func withResolvedDirectory<Value>(
    account: CloudAccount, read: (URL) throws -> Value
  ) throws -> Value {
    try Task.checkCancellation()
    try validateBinding(for: account)
    let url: URL
    var stale = false
    do {
      url = try URL(
        resolvingBookmarkData: bookmark, options: .withoutUI, relativeTo: nil,
        bookmarkDataIsStale: &stale)
    } catch { throw FolderBackupSourceError.permission }
    guard !stale else { throw FolderBackupSourceError.stale }
    guard url.isFileURL, url.startAccessingSecurityScopedResource() else {
      throw FolderBackupSourceError.permission
    }
    defer { url.stopAccessingSecurityScopedResource() }
    try Self.requireDirectory(url)
    return try read(url)
  }

  static func coordinatedRead<Value: Sendable>(
    _ url: URL, failure: FolderBackupSourceError, read: @escaping @Sendable (URL) throws -> Value
  ) throws -> Value {
    let result = CoordinatedResult<Value>()
    var coordinationError: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(
      readingItemAt: url, options: .withoutChanges, error: &coordinationError
    ) { coordinated in
      result.value.withLock { output in
        output = Result {
          try Task.checkCancellation()
          return try read(coordinated)
        }
      }
    }
    try Task.checkCancellation()
    guard coordinationError == nil, let value = result.value.withLock({ $0 }) else {
      throw failure
    }
    return try value.get()
  }

  static func coordinatedSyncWrite(
    _ url: URL, write: @escaping @Sendable (URL) throws -> Void
  ) throws {
    let result = CoordinatedResult<Void>()
    var coordinationError: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(
      writingItemAt: url, options: [], error: &coordinationError
    ) { coordinated in
      result.value.withLock { output in
        output = Result {
          try Task.checkCancellation()
          try write(coordinated)
        }
      }
    }
    guard coordinationError == nil else {
      if result.value.withLock({ $0 }) != nil { throw FolderSyncLocalError.publicationUncertain }
      throw FolderSyncLocalError.storage
    }
    guard let value = result.value.withLock({ $0 }) else { throw FolderSyncLocalError.storage }
    try value.get()
  }

  private final class CoordinatedResult<Value: Sendable>: Sendable {
    let value = Mutex<Result<Value, any Error>?>(nil)
  }

  func validateBinding(for account: CloudAccount) throws {
    try Self.validateAccount(account)
    guard version == 1, Self.validBookmark(bookmark) else {
      throw FolderBackupSourceError.invalidBookmark
    }
    guard accountID.utf8.elementsEqual(account.id.utf8),
      server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw FolderBackupSourceError.wrongAccount }
  }

  public func cameraGrant(sourceID: UUID, account: CloudAccount) throws
    -> EncryptedCameraBackupPlan.SourceGrant
  {
    try validateBinding(for: account)
    return .init(sourceID: sourceID, account: account, bookmark: bookmark)
  }

  func matchesBinding(_ other: Self) -> Bool {
    version == other.version && accountID.utf8.elementsEqual(other.accountID.utf8)
      && server.absoluteString.utf8.elementsEqual(other.server.absoluteString.utf8)
      && bookmark == other.bookmark
  }

  static func scan(
    _ directory: URL, maximumEntries: Int = FolderBackupSource.maximumEntries,
    excluding: ([String], Bool) throws -> Bool
  ) throws -> FolderBackupInventory {
    try requireDirectory(directory)
    guard (1...Self.maximumEntries).contains(maximumEntries) else {
      throw FolderBackupSourceError.inventoryLimit
    }
    let failed = Mutex(false)
    guard
      let enumerator = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: Array(keys),
        options: [],
        errorHandler: { _, _ in
          failed.withLock { $0 = true }
          return false
        })
    else { throw FolderBackupSourceError.incompleteInventory }
    let prefix = directory.standardizedFileURL.pathComponents
    var files: [FolderBackupFile] = []
    var visited = 0
    var pathBytes = 0
    var excluded = 0
    var special = 0
    for case let url as URL in enumerator {
      try Task.checkCancellation()
      visited += 1
      let components = url.standardizedFileURL.pathComponents
      guard visited <= maximumEntries, components.count > prefix.count,
        components.count - prefix.count <= maximumDepth,
        zip(prefix, components).allSatisfy({ pair in pair.0.utf8.elementsEqual(pair.1.utf8) })
      else { throw FolderBackupSourceError.inventoryLimit }
      let relative = Array(components.dropFirst(prefix.count))
      pathBytes += relative.reduce(0) { $0 + $1.utf8.count }
      guard pathBytes <= maximumInventoryPathBytes else {
        throw FolderBackupSourceError.inventoryLimit
      }
      let values: URLResourceValues
      do { values = try url.resourceValues(forKeys: keys) } catch {
        throw FolderBackupSourceError.incompleteInventory
      }
      guard values.isSymbolicLink == false, values.isAliasFile != true, values.isPackage != true,
        values.isDirectory == true || values.isRegularFile == true
      else {
        enumerator.skipDescendants()
        special += 1
        continue
      }
      if try excluding(relative, values.isDirectory == true) {
        enumerator.skipDescendants()
        excluded += 1
        continue
      }
      guard (try? relative.forEach(EndpointPolicy.validateName)) != nil else {
        throw FolderBackupSourceError.incompleteInventory
      }
      if values.isDirectory == true { continue }
      guard let size = values.fileSize, size >= 0 else {
        throw FolderBackupSourceError.incompleteInventory
      }
      files.append(
        FolderBackupFile(
          relativePath: relative, size: Int64(size), lastModified: values.contentModificationDate,
          contentType: values.contentType?.preferredMIMEType))
    }
    try Task.checkCancellation()
    guard !failed.withLock({ $0 }) else { throw FolderBackupSourceError.incompleteInventory }
    return FolderBackupInventory(
      files: files, excludedEntries: excluded, skippedSpecialEntries: special)
  }

  private static func requireDirectory(_ directory: URL) throws {
    guard directory.isFileURL,
      let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
      values.isDirectory == true, values.isSymbolicLink == false
    else { throw FolderBackupSourceError.invalidFolder }
  }

  private static func validBookmark(_ bytes: Data) -> Bool {
    (1...maximumBookmarkBytes).contains(bytes.count)
  }

  private static func validateAccount(_ account: CloudAccount) throws {
    try EndpointPolicy.validate(account.server)
    guard (1...4_096).contains(account.id.utf8.count),
      !account.id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw FolderBackupSourceError.wrongAccount }
  }
}
