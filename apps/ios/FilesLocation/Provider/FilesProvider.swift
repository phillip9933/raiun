import Darwin
import FileProvider
import Foundation
import UniformTypeIdentifiers

private func unavailable(_ code: NSFileProviderError.Code) -> NSError {
  NSError(domain: NSFileProviderErrorDomain, code: code.rawValue)
}

private func deliveryError(_ error: Error) -> Error {
  if error is CancellationError { return CocoaError(.userCancelled) }
  switch error as? FilesSnapshot.Failure {
  case .staleDomain?: return unavailable(.noSuchItem)
  case .some: return unavailable(.providerDomainTemporarilyUnavailable)
  case nil: return error
  }
}

private final class CopyItem: NSObject, NSFileProviderItemProtocol {
  let itemIdentifier: NSFileProviderItemIdentifier
  let parentItemIdentifier: NSFileProviderItemIdentifier = .rootContainer
  let filename: String
  let contentType: UTType
  let documentSize: NSNumber?
  let childItemCount: NSNumber?
  let itemVersion: NSFileProviderItemVersion

  init(_ entry: FilesSnapshot.Entry) {
    itemIdentifier = NSFileProviderItemIdentifier(entry.id.uuidString)
    filename = entry.name
    contentType = UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data
    documentSize = NSNumber(value: entry.size)
    childItemCount = nil
    itemVersion = NSFileProviderItemVersion(
      contentVersion: entry.digest, metadataVersion: Data(entry.id.uuidString.utf8))
  }

  init(root: UUID, children: Int) {
    itemIdentifier = .rootContainer
    filename = FilesDomain.name
    contentType = .folder
    documentSize = nil
    childItemCount = NSNumber(value: children)
    let version = Data(root.uuidString.utf8)
    itemVersion = NSFileProviderItemVersion(contentVersion: version, metadataVersion: version)
  }

  var capabilities: NSFileProviderItemCapabilities {
    documentSize == nil ? [.allowsReading, .allowsContentEnumerating] : [.allowsReading]
  }
  var fileSystemFlags: NSFileProviderFileSystemFlags {
    documentSize == nil ? [.userReadable, .userExecutable] : [.userReadable]
  }
}

private final class SnapshotLifetime: @unchecked Sendable {
  private let lock = NSRecursiveLock()
  private var valid = true

  func check() throws {
    guard lock.withLock({ valid }) else { throw unavailable(.providerDomainTemporarilyUnavailable) }
  }
  func deliver<T>(_ body: () throws -> T) throws -> T {
    try lock.withLock {
      guard valid else { throw unavailable(.providerDomainTemporarilyUnavailable) }
      return try body()
    }
  }
  func end() { lock.withLock { valid = false } }
}

/// The domain reference is read-only. Its lifetime is synchronized separately.
private struct SnapshotAccess: @unchecked Sendable {
  let domain: NSFileProviderDomain
  let lifetime: SnapshotLifetime

  func checked() throws -> (UUID, FilesSnapshot) {
    try lifetime.check()
    guard let id = FilesDomain.uuid(domain.identifier) else { throw unavailable(.noSuchItem) }
    let storage = try FilesDomain.storage()
    guard try storage.currentDomain() == id else { throw unavailable(.noSuchItem) }
    return (id, storage)
  }

  func items() throws -> (UUID, [FilesSnapshot.Entry]) {
    let (id, storage) = try checked()
    let entries = try storage.entries(domain: id)
    _ = try checked()
    return (id, entries)
  }

  func deliver<T>(_ id: UUID, _ body: () throws -> T) throws -> T {
    try lifetime.deliver {
      guard FilesDomain.uuid(domain.identifier) == id else { throw unavailable(.noSuchItem) }
      return try FilesDomain.storage().deliver(domain: id, body)
    }
  }
}

private final class CopyEnumerator: NSObject, NSFileProviderEnumerator {
  private let lifetime = SnapshotLifetime()
  private let access: SnapshotAccess
  private let container: NSFileProviderItemIdentifier
  private let anchor: NSFileProviderSyncAnchor

  init(_ container: NSFileProviderItemIdentifier, access: SnapshotAccess) throws {
    guard container == .rootContainer || container == .workingSet || container == .trashContainer
    else { throw unavailable(.noSuchItem) }
    let (id, _) = try access.checked()
    self.container = container
    self.access = access
    anchor = NSFileProviderSyncAnchor(Data((id.uuidString + "/" + container.rawValue).utf8))
  }

  func invalidate() { lifetime.end() }

  func enumerateItems(
    for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage
  ) {
    do {
      try lifetime.check()
      guard
        page.rawValue == NSFileProviderPage.initialPageSortedByName as Data
          || page.rawValue == NSFileProviderPage.initialPageSortedByDate as Data
      else { throw unavailable(.pageExpired) }
      let (id, entries) = try access.items()
      try lifetime.deliver {
        try access.deliver(id) {
          if container != .trashContainer { observer.didEnumerate(entries.map(CopyItem.init)) }
          observer.finishEnumerating(upTo: nil)
        }
      }
    } catch { observer.finishEnumeratingWithError(deliveryError(error)) }
  }

  func enumerateChanges(
    for observer: NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor
  ) {
    do {
      try lifetime.check()
      let (id, _) = try access.checked()
      guard syncAnchor == anchor else { throw unavailable(.syncAnchorExpired) }
      try lifetime.deliver {
        try access.deliver(id) {
          observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
        }
      }
    } catch { observer.finishEnumeratingWithError(deliveryError(error)) }
  }

  func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
    do {
      try lifetime.check()
      let (id, _) = try access.checked()
      try lifetime.deliver { try access.deliver(id) { completionHandler(anchor) } }
    } catch { completionHandler(nil) }
  }
}

final class FilesProvider: NSObject, NSFileProviderReplicatedExtension {
  private let access: SnapshotAccess
  private let hydration = DispatchQueue(label: "app.raiun.ios.files.hydration", qos: .userInitiated)

  required init(domain: NSFileProviderDomain) {
    access = SnapshotAccess(domain: domain, lifetime: SnapshotLifetime())
    super.init()
  }

  func invalidate() { access.lifetime.end() }

  func item(
    for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
    completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
  ) -> Progress {
    let progress = Progress(totalUnitCount: 1)
    do {
      let (id, entries) = try access.items()
      let item: CopyItem
      if identifier == .rootContainer {
        item = CopyItem(root: id, children: entries.count)
      } else {
        guard let entry = entries.first(where: { $0.id.uuidString == identifier.rawValue })
        else { throw unavailable(.noSuchItem) }
        item = CopyItem(entry)
      }
      try access.deliver(id) {
        progress.completedUnitCount = 1
        completionHandler(item, nil)
      }
    } catch { completionHandler(nil, deliveryError(error)) }
    return progress
  }

  func enumerator(
    for container: NSFileProviderItemIdentifier, request: NSFileProviderRequest
  ) throws -> NSFileProviderEnumerator {
    do { return try CopyEnumerator(container, access: access) } catch { throw deliveryError(error) }
  }

  func fetchContents(
    for identifier: NSFileProviderItemIdentifier,
    version requestedVersion: NSFileProviderItemVersion?,
    request: NSFileProviderRequest,
    completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
  ) -> Progress {
    let delivery = PendingFetch(
      identifier: identifier, requestedVersion: requestedVersion, completion: completionHandler)
    hydration.async { [access] in delivery.run(in: access) }
    return delivery.progress
  }

  func createItem(
    basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
    options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) ->
      Void
  ) -> Progress {
    completionHandler(nil, fields, false, readOnlyError)
    return Progress(totalUnitCount: 1)
  }

  func modifyItem(
    _ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion,
    changedFields: NSFileProviderItemFields, contents newContents: URL?,
    options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest,
    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) ->
      Void
  ) -> Progress {
    completionHandler(nil, changedFields, false, readOnlyError)
    return Progress(totalUnitCount: 1)
  }

  func deleteItem(
    identifier: NSFileProviderItemIdentifier, baseVersion: NSFileProviderItemVersion,
    options: NSFileProviderDeleteItemOptions, request: NSFileProviderRequest,
    completionHandler: @escaping (Error?) -> Void
  ) -> Progress {
    completionHandler(readOnlyError)
    return Progress(totalUnitCount: 1)
  }

  private var readOnlyError: CocoaError { CocoaError(.fileWriteNoPermission) }
}

/// A request owns its callback and immutable arguments. One serial worker
/// invokes the callback exactly once. Progress can be cancelled by Files.
private final class PendingFetch: @unchecked Sendable {
  let progress = Progress(totalUnitCount: 1)
  private let identifier: NSFileProviderItemIdentifier
  private let requestedVersion: NSFileProviderItemVersion?
  private let completion: (URL?, NSFileProviderItem?, Error?) -> Void

  init(
    identifier: NSFileProviderItemIdentifier, requestedVersion: NSFileProviderItemVersion?,
    completion: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
  ) {
    self.identifier = identifier
    self.requestedVersion = requestedVersion
    self.completion = completion
    progress.isCancellable = true
  }

  func run(in access: SnapshotAccess) {
    var staged: URL?
    do {
      try requireProgress()
      let (id, entries) = try access.items()
      guard let entry = entries.first(where: { $0.id.uuidString == identifier.rawValue }),
        let manager = NSFileProviderManager(for: access.domain)
      else { throw unavailable(.noSuchItem) }
      let item = CopyItem(entry)
      if let version = requestedVersion {
        guard version.contentVersion == item.itemVersion.contentVersion,
          version.metadataVersion == item.itemVersion.metadataVersion
        else { throw unavailable(.versionNoLongerAvailable) }
      }
      let (_, storage) = try access.checked()
      let bytes = try storage.read(domain: id, id: entry.id)
      try requireProgress()
      let file = try manager.temporaryDirectoryURL().appendingPathComponent(UUID().uuidString)
      try stage(bytes, at: file, owned: &staged)
      try access.deliver(id) {
        try requireProgress()
        progress.completedUnitCount = 1
        completion(file, item, nil)
      }
    } catch {
      if let staged { try? FileManager.default.removeItem(at: staged) }
      completion(nil, nil, deliveryError(error))
    }
  }

  private func requireProgress() throws {
    guard !progress.isCancelled else { throw CancellationError() }
  }

  private func stage(_ bytes: Data, at file: URL, owned: inout URL?) throws {
    let path = file.path.hasPrefix("/var/") ? "/private" + file.path : file.path
    let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    owned = file
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    try FileManager.default.setAttributes(
      [.protectionKey: FileProtectionType.complete], ofItemAtPath: path)
    var attributes = URLResourceValues()
    attributes.isExcludedFromBackup = true
    var temporary = file
    try temporary.setResourceValues(attributes)
    let protection = try FileManager.default.attributesOfItem(atPath: path)[.protectionKey]
    guard
      protection as? FileProtectionType == .complete
        || protection as? String == FileProtectionType.complete.rawValue,
      try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
    else { throw CocoaError(.fileWriteNoPermission) }
    try handle.write(contentsOf: bytes)
    try handle.synchronize()
  }
}
