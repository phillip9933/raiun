import Combine
import Darwin
import Foundation

enum UploadPickerError: Error, LocalizedError {
  case unsupportedCopy, changedCopy, storage, cleanup
  var errorDescription: String? {
    switch self {
    case .unsupportedCopy:
      "This provider did not return a supported private file copy. Choose a different file or provider."
    case .changedCopy:
      "The temporary file changed. Its replacement was not removed. Retry account recovery."
    case .storage:
      "The temporary file could not be prepared securely. Unlock your device and try again."
    case .cleanup:
      "A temporary file could not be removed. Keep Raiun open and retry cleanup."
    }
  }
}

struct UploadPickerCopy: Identifiable {
  let id: UUID
  let accountID: String
  let url: URL
  var size: Int64 { record.fingerprint.size }
  fileprivate let record: UploadPickerCopies.Record
}

/// Only accepts URLs delivered by this app's asCopy document picker. Receipts
/// authorize cleanup of exact private copies, never of the provider's original.
/// Call cleanupAll at startup and cleanup(accountID:) after cancel-and-await.
@MainActor
final class UploadPickerCopies: ObservableObject {
  static let shared = UploadPickerCopies()
  @Published private(set) var failedCount = 0
  private let container: URL
  private let temporary: URL
  private var failed: [UUID: UploadPickerCopy] = [:]
  private var receipts: URL {
    container.appendingPathComponent(
      "Library/Application Support/Raiun/PickerCopies", isDirectory: true)
  }

  fileprivate struct Fingerprint: Codable, Equatable {
    let device: Int64
    let inode: UInt64
    let size: Int64
    let birth: Int
    let birthNanos: Int
    let changed: Int
    let changedNanos: Int
    let modified: Int
    let modifiedNanos: Int
    init(_ value: stat) {
      device = Int64(value.st_dev)
      inode = UInt64(value.st_ino)
      size = value.st_size
      birth = value.st_birthtimespec.tv_sec
      birthNanos = value.st_birthtimespec.tv_nsec
      changed = value.st_ctimespec.tv_sec
      changedNanos = value.st_ctimespec.tv_nsec
      modified = value.st_mtimespec.tv_sec
      modifiedNanos = value.st_mtimespec.tv_nsec
    }

    func sameContentIdentity(as other: Self) -> Bool {
      device == other.device && inode == other.inode && size == other.size && birth == other.birth
        && birthNanos == other.birthNanos && modified == other.modified
        && modifiedNanos == other.modifiedNanos
    }
  }

  fileprivate struct Record: Codable {
    enum Phase: String, Codable { case securing, ready }
    let version: Int
    let id: UUID
    let accountID: String
    // Container-relative paths survive a sandbox relocation and stay confined.
    let components: [String]
    let phase: Phase
    let fingerprint: Fingerprint
  }

  private init() {
    container =
      URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
      .resolvingSymlinksInPath().standardizedFileURL
    temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
  }

  #if DEBUG
    // DEV-LIMIT(IOS-007): Synthetic app-container boundary tests only.
    init(testContainer: URL) {
      container = testContainer.resolvingSymlinksInPath().standardizedFileURL
      temporary = container.appendingPathComponent("tmp", isDirectory: true)
    }
  #endif

  func accept(url: URL, accountID: String) throws -> UploadPickerCopy {
    guard let account = UUID(uuidString: accountID) else { throw UploadPickerError.storage }
    let canonical = try privateCopyURL(url)
    let parent = try directory(canonical.deletingLastPathComponent(), create: false)
    guard parent >= 0 else { throw UploadPickerError.unsupportedCopy }
    defer { Darwin.close(parent) }
    let descriptor = Darwin.openat(
      parent, canonical.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else { throw UploadPickerError.unsupportedCopy }
    defer { Darwin.close(descriptor) }
    let before = try fingerprint(
      descriptor: descriptor, parent: parent, name: canonical.lastPathComponent)
    let id = UUID()
    func identifiedCopy(_ fingerprint: Fingerprint, phase: Record.Phase) -> UploadPickerCopy {
      let record = Record(
        version: 2, id: id, accountID: account.uuidString.lowercased(),
        components: Array(canonical.pathComponents.dropFirst(container.pathComponents.count)),
        phase: phase, fingerprint: fingerprint)
      return UploadPickerCopy(id: id, accountID: record.accountID, url: canonical, record: record)
    }
    var copy = identifiedCopy(before, phase: .securing)
    // Retain before writing: a failed receipt write plus failed unlink must remain retryable.
    failed[copy.id] = copy
    do {
      // Securing permits our ctime-only protection changes across a process exit;
      // it still rejects changed content, replaced inodes and additional links.
      try save(copy.record)
      var protectionFailed = false
      do {
        guard Darwin.fchmod(descriptor, 0o600) == 0 else { throw UploadPickerError.storage }
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: canonical.path)
      } catch {
        protectionFailed = true
      }
      guard Darwin.fsync(descriptor) == 0 else { throw UploadPickerError.storage }
      let after = try fingerprint(
        descriptor: descriptor, parent: parent, name: canonical.lastPathComponent)
      guard before.sameContentIdentity(as: after)
      else { throw UploadPickerError.changedCopy }
      copy = identifiedCopy(after, phase: .ready)
      failed[copy.id] = copy
      // Capture ctime after our own protection changes, before handing off.
      try save(copy.record)
      guard !protectionFailed else { throw UploadPickerError.storage }
      failed[copy.id] = nil
      failedCount = failed.count
      return copy
    } catch {
      do {
        try release(copy)
      } catch {
        failedCount = failed.count
        throw UploadPickerError.cleanup
      }
      throw UploadPickerError.storage
    }
  }

  func requireUnchanged(_ copy: UploadPickerCopy, accountID: String) throws {
    guard let account = UUID(uuidString: accountID), copy.record.phase == .ready,
      copy.accountID == account.uuidString.lowercased(), failed[copy.id] == nil
    else { throw UploadPickerError.changedCopy }
    let url = try sourceURL(copy.record)
    guard FileVersionsContext.sameURL(url, copy.url) else { throw UploadPickerError.changedCopy }
    let parent = try directory(url.deletingLastPathComponent(), create: false)
    guard parent >= 0 else { throw UploadPickerError.changedCopy }
    defer { Darwin.close(parent) }
    let descriptor = Darwin.openat(
      parent, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else { throw UploadPickerError.changedCopy }
    defer { Darwin.close(descriptor) }
    guard
      try fingerprint(descriptor: descriptor, parent: parent, name: url.lastPathComponent)
        == copy.record.fingerprint
    else { throw UploadPickerError.changedCopy }
  }

  func release(_ copy: UploadPickerCopy) throws {
    do {
      let url = try sourceURL(copy.record)
      let parent = try directory(url.deletingLastPathComponent(), create: false)
      if parent >= 0 {
        defer { Darwin.close(parent) }
        var info = stat()
        if Darwin.fstatat(parent, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 {
          let current = Fingerprint(info)
          let matches =
            copy.record.phase == .securing
            ? copy.record.fingerprint.sameContentIdentity(as: current)
            : copy.record.fingerprint == current
          guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, matches
          else { throw UploadPickerError.changedCopy }
          guard Darwin.unlinkat(parent, url.lastPathComponent, 0) == 0 || errno == ENOENT else {
            throw UploadPickerError.cleanup
          }
        } else if errno != ENOENT {
          throw UploadPickerError.cleanup
        }
        guard Darwin.fsync(parent) == 0 else { throw UploadPickerError.cleanup }
      }
      try removeReceipt(copy.record)
      failed[copy.id] = nil
      failedCount = failed.count
    } catch {
      failed[copy.id] = copy
      failedCount = failed.count
      throw error
    }
  }

  func retryFailed() throws {
    var problem = false
    for copy in Array(failed.values) {
      do {
        try release(copy)
      } catch {
        problem = true
      }
    }
    if problem { throw UploadPickerError.cleanup }
  }

  func hasFailedCleanup(accountID: String) -> Bool {
    guard let account = UUID(uuidString: accountID) else { return false }
    let id = account.uuidString.lowercased()
    return failed.values.contains { $0.accountID == id }
  }

  func retryFailed(accountID: String) throws {
    guard let account = UUID(uuidString: accountID) else { throw UploadPickerError.storage }
    let id = account.uuidString.lowercased()
    var problem = false
    for copy in Array(failed.values) where copy.accountID == id {
      do {
        try release(copy)
      } catch {
        problem = true
      }
    }
    if problem { throw UploadPickerError.cleanup }
  }

  func cleanup(accountID: String) throws {
    guard let account = UUID(uuidString: accountID) else { throw UploadPickerError.storage }
    let id = account.uuidString.lowercased()
    for copy in Array(failed.values) where copy.accountID == id { try release(copy) }
    let directoryURL = receipts.appendingPathComponent(id, isDirectory: true)
    let descriptor = try directory(directoryURL, create: false)
    guard descriptor >= 0 else { return }
    defer { Darwin.close(descriptor) }
    let names = try FileManager.default.contentsOfDirectory(atPath: directoryURL.path).sorted()
    for name in names.prefix(128) {
      guard name.hasSuffix(".json"), let copyID = UUID(uuidString: String(name.dropLast(5))),
        name == copyID.uuidString.lowercased() + ".json"
      else { throw UploadPickerError.cleanup }
      let file = Darwin.openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
      guard file >= 0 else { throw UploadPickerError.cleanup }
      let record: Record
      do {
        defer { Darwin.close(file) }
        var info = stat()
        guard Darwin.fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_size >= 0, info.st_size <= 16 * 1_024
        else { throw UploadPickerError.cleanup }
        let data = try FileHandle(fileDescriptor: file, closeOnDealloc: false).readToEnd() ?? Data()
        record = try JSONDecoder().decode(Record.self, from: data)
      }
      guard record.version == 2, record.id == copyID, record.accountID == id else {
        throw UploadPickerError.cleanup
      }
      let copy = UploadPickerCopy(
        id: record.id, accountID: id, url: try sourceURL(record), record: record)
      try release(copy)
    }
    if names.count > 128 { throw UploadPickerError.cleanup }
    let parent = try directory(receipts, create: false)
    guard parent >= 0 else { throw UploadPickerError.cleanup }
    defer { Darwin.close(parent) }
    guard Darwin.unlinkat(parent, id, AT_REMOVEDIR) == 0 || errno == ENOENT,
      Darwin.fsync(parent) == 0
    else { throw UploadPickerError.cleanup }
  }

  func cleanupAll() throws {
    try retryFailed()
    let descriptor = try directory(receipts, create: false)
    guard descriptor >= 0 else { return }
    defer { Darwin.close(descriptor) }
    let names = try FileManager.default.contentsOfDirectory(atPath: receipts.path).sorted()
    for name in names.prefix(128) {
      guard let account = UUID(uuidString: name), name == account.uuidString.lowercased() else {
        throw UploadPickerError.cleanup
      }
      try cleanup(accountID: name)
    }
    if names.count > 128 { throw UploadPickerError.cleanup }
  }

  private func privateCopyURL(_ url: URL) throws -> URL {
    guard url.isFileURL, url.query == nil, url.fragment == nil, url.user == nil,
      url.password == nil,
      url.host == nil || url.host == "" || url.host == "localhost",
      !url.path.utf8.contains(0), !url.hasDirectoryPath, !url.lastPathComponent.isEmpty
    else { throw UploadPickerError.unsupportedCopy }
    let canonical = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
      .appendingPathComponent(url.lastPathComponent)
    let inbox = container.appendingPathComponent("Documents/Inbox", isDirectory: true)
    guard inside(temporary, container), inside(canonical, container),
      inside(canonical, temporary) || inside(canonical, inbox)
    else { throw UploadPickerError.unsupportedCopy }
    return canonical
  }

  private func sourceURL(_ record: Record) throws -> URL {
    guard !record.components.isEmpty,
      record.components.allSatisfy({
        !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.utf8.contains(0)
      })
    else { throw UploadPickerError.unsupportedCopy }
    let url = record.components.reduce(container) { $0.appendingPathComponent($1) }
    return try privateCopyURL(url)
  }

  private func inside(_ url: URL, _ root: URL) -> Bool {
    let child = url.standardizedFileURL.pathComponents
    let parent = root.standardizedFileURL.pathComponents
    return child.count > parent.count && Array(child.prefix(parent.count)) == parent
  }

  private func fingerprint(descriptor: Int32, parent: Int32, name: String) throws -> Fingerprint {
    var opened = stat()
    var named = stat()
    guard Darwin.fstat(descriptor, &opened) == 0,
      Darwin.fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
      opened.st_mode & S_IFMT == S_IFREG, named.st_mode & S_IFMT == S_IFREG,
      opened.st_nlink == 1, named.st_nlink == 1, opened.st_size >= 0,
      Fingerprint(opened) == Fingerprint(named)
    else { throw UploadPickerError.unsupportedCopy }
    return Fingerprint(opened)
  }

  private func receiptURL(_ record: Record) -> URL {
    receipts.appendingPathComponent(record.accountID, isDirectory: true)
      .appendingPathComponent(record.id.uuidString.lowercased() + ".json")
  }

  private func save(_ record: Record) throws {
    let url = receiptURL(record)
    let descriptor = try directory(url.deletingLastPathComponent(), create: true)
    guard descriptor >= 0 else { throw UploadPickerError.storage }
    defer { Darwin.close(descriptor) }
    var excluded = receipts
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try excluded.setResourceValues(values)
    let root = try directory(receipts, create: false)
    guard root >= 0 else { throw UploadPickerError.storage }
    defer { Darwin.close(root) }
    guard Darwin.fsync(root) == 0 else { throw UploadPickerError.storage }
    let data = try JSONEncoder().encode(record)
    guard data.count <= 16 * 1_024 else { throw UploadPickerError.storage }
    try data.write(to: url, options: [.atomic, .completeFileProtection])
    let file = Darwin.openat(descriptor, url.lastPathComponent, O_RDONLY | O_NOFOLLOW)
    guard file >= 0 else { throw UploadPickerError.storage }
    defer { Darwin.close(file) }
    guard Darwin.fchmod(file, 0o600) == 0, Darwin.fsync(file) == 0, Darwin.fsync(descriptor) == 0
    else {
      throw UploadPickerError.storage
    }
  }

  private func removeReceipt(_ record: Record) throws {
    let url = receiptURL(record)
    let descriptor = try directory(url.deletingLastPathComponent(), create: false)
    guard descriptor >= 0 else { return }
    defer { Darwin.close(descriptor) }
    guard Darwin.unlinkat(descriptor, url.lastPathComponent, 0) == 0 || errno == ENOENT,
      Darwin.fsync(descriptor) == 0
    else { throw UploadPickerError.cleanup }
  }

  /// Walk only beneath the canonical app container, refusing every symlink component.
  private func directory(_ url: URL, create: Bool) throws -> Int32 {
    guard inside(url, container) || url == container else {
      throw UploadPickerError.unsupportedCopy
    }
    var descriptor = Darwin.open(container.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard descriptor >= 0 else { throw UploadPickerError.storage }
    do {
      let components = url.pathComponents.dropFirst(container.pathComponents.count)
      for component in components {
        if create, Darwin.mkdirat(descriptor, component, 0o700) != 0, errno != EEXIST {
          throw UploadPickerError.storage
        }
        let next = Darwin.openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if next < 0 {
          if !create, errno == ENOENT {
            // Complete a prior deletion before its cleanup receipt can disappear.
            guard Darwin.fsync(descriptor) == 0 else { throw UploadPickerError.storage }
            Darwin.close(descriptor)
            return -1
          }
          throw UploadPickerError.unsupportedCopy
        }
        if create, Darwin.fsync(descriptor) != 0 {
          Darwin.close(next)
          throw UploadPickerError.storage
        }
        Darwin.close(descriptor)
        descriptor = next
      }
      if create {
        guard Darwin.fchmod(descriptor, 0o700) == 0 else { throw UploadPickerError.storage }
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        guard Darwin.fsync(descriptor) == 0 else { throw UploadPickerError.storage }
      }
      return descriptor
    } catch {
      Darwin.close(descriptor)
      throw error
    }
  }
}
