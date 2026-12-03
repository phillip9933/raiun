import Darwin
import Foundation

struct PreviewFileIdentity: Equatable, Sendable {
  let device: dev_t
  let inode: ino_t
  let length: Int64
  let birthSeconds: Int
  let birthNanoseconds: Int
  let modifiedSeconds: Int
  let modifiedNanoseconds: Int
  let changedSeconds: Int
  let changedNanoseconds: Int

  init(_ info: stat) {
    device = info.st_dev
    inode = info.st_ino
    length = info.st_size
    birthSeconds = info.st_birthtimespec.tv_sec
    birthNanoseconds = info.st_birthtimespec.tv_nsec
    modifiedSeconds = info.st_mtimespec.tv_sec
    modifiedNanoseconds = info.st_mtimespec.tv_nsec
    changedSeconds = info.st_ctimespec.tv_sec
    changedNanoseconds = info.st_ctimespec.tv_nsec
  }

  func sameDirectory(_ other: Self) -> Bool {
    device == other.device && inode == other.inode
      && birthSeconds == other.birthSeconds && birthNanoseconds == other.birthNanoseconds
  }
}

struct PreviewDirectory {
  let descriptor: Int32
  let url: URL
  let identity: PreviewFileIdentity
}

/// Purpose-specific private directory operations; never follows a cleanup leaf.
struct PreviewFilesDisk: Sendable {
  let root: URL

  init(root: URL) throws {
    guard root.isFileURL, root.query == nil, root.fragment == nil,
      root.user == nil, root.password == nil,
      root.host == nil || root.host == "" || root.host == "localhost",
      !root.path.utf8.contains(0), root.path != "/", !root.lastPathComponent.isEmpty
    else { throw PreviewFilesError.invalidPath }
    self.root =
      root.deletingLastPathComponent().resolvingSymlinksInPath()
      .appendingPathComponent(root.lastPathComponent, isDirectory: true).standardizedFileURL
  }

  func withAccount<T>(_ accountID: String, _ body: (PreviewDirectory) throws -> T) throws -> T {
    guard let id = UUID(uuidString: accountID) else { throw PreviewFilesError.invalidPath }
    let library = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard library >= 0 else { throw PreviewFilesError.invalidPath }
    defer { Darwin.close(library) }
    let previews = try directory("Previews", in: library, parentURL: root, create: true)
    defer { Darwin.close(previews.descriptor) }
    let account = try directory(
      id.uuidString.lowercased(), in: previews.descriptor, parentURL: previews.url, create: true)
    defer { Darwin.close(account.descriptor) }
    return try body(account)
  }

  func directory(_ name: String, in parent: Int32, parentURL: URL, create: Bool) throws
    -> PreviewDirectory
  {
    if create {
      guard Darwin.mkdirat(parent, name, mode_t(0o700)) == 0 || errno == EEXIST else {
        throw PreviewFilesError.storage
      }
    }
    let descriptor = Darwin.openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard descriptor >= 0 else { throw PreviewFilesError.invalidPath }
    let url = parentURL.appendingPathComponent(name, isDirectory: true)
    do {
      if create {
        try protect(url, descriptor: descriptor, mode: 0o700)
        var excluded = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        try sync(parent)
      }
      var info = stat()
      guard Darwin.fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
        info.st_mode & 0o777 == 0o700
      else { throw PreviewFilesError.invalidPath }
      return PreviewDirectory(descriptor: descriptor, url: url, identity: PreviewFileIdentity(info))
    } catch {
      Darwin.close(descriptor)
      if let known = error as? PreviewFilesError { throw known }
      throw PreviewFilesError.storage
    }
  }

  func information(_ name: String, in directory: Int32) throws -> stat? {
    var info = stat()
    guard Darwin.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return nil }
      throw PreviewFilesError.storage
    }
    return info
  }

  func fileIdentity(_ name: String, in directory: Int32, secureAt url: URL? = nil) throws
    -> PreviewFileIdentity
  {
    guard let named = try information(name, in: directory), named.st_mode & S_IFMT == S_IFREG,
      named.st_mode & 0o777 == 0o600, named.st_nlink == 1,
      named.st_size >= 0, named.st_size <= PreviewFiles.maximumBytes
    else { throw PreviewFilesError.invalidFile }
    let access = url == nil ? O_RDONLY : O_RDWR
    let file = Darwin.openat(directory, name, access | O_NOFOLLOW | O_NONBLOCK)
    guard file >= 0 else { throw PreviewFilesError.invalidFile }
    defer { Darwin.close(file) }
    var opened = stat()
    guard Darwin.fstat(file, &opened) == 0,
      PreviewFileIdentity(named) == PreviewFileIdentity(opened),
      opened.st_nlink == 1, opened.st_mode & S_IFMT == S_IFREG
    else { throw PreviewFilesError.fileChanged }
    if let url {
      try protect(url, descriptor: file, mode: 0o600)
      try sync(file)
    }
    guard Darwin.fstat(file, &opened) == 0,
      let current = try information(name, in: directory),
      PreviewFileIdentity(opened) == PreviewFileIdentity(current),
      current.st_nlink == 1, current.st_mode & S_IFMT == S_IFREG,
      current.st_mode & 0o777 == 0o600
    else { throw PreviewFilesError.fileChanged }
    return PreviewFileIdentity(current)
  }

  func removed(in directory: Int32) throws -> Bool {
    guard try information("removed", in: directory) != nil else { return false }
    guard try fileIdentity("removed", in: directory).length == 0 else {
      throw PreviewFilesError.invalidFile
    }
    return true
  }

  func markRemoved(_ account: PreviewDirectory) throws {
    let exists = try removed(in: account.descriptor)
    let flags = O_WRONLY | O_NOFOLLOW | O_NONBLOCK | (exists ? 0 : O_CREAT | O_EXCL)
    let descriptor = Darwin.openat(
      account.descriptor, "removed", flags, mode_t(0o600))
    guard descriptor >= 0 else { throw PreviewFilesError.storage }
    defer { Darwin.close(descriptor) }
    try protect(account.url.appendingPathComponent("removed"), descriptor: descriptor, mode: 0o600)
    try sync(descriptor)
    try sync(account.descriptor)
  }

  func names(in directory: Int32, maximum: Int, skipMarker: Bool = false) throws -> (
    values: [String], more: Bool
  ) {
    let duplicate = Darwin.dup(directory)
    guard duplicate >= 0 else { throw PreviewFilesError.storage }
    guard let stream = Darwin.fdopendir(duplicate) else {
      Darwin.close(duplicate)
      throw PreviewFilesError.storage
    }
    defer { Darwin.closedir(stream) }
    var result: [String] = []
    while true {
      errno = 0
      guard let entry = Darwin.readdir(stream) else {
        guard errno == 0 else { throw PreviewFilesError.storage }
        return (result, false)
      }
      let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
      let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
          String(validatingCString: $0)
        }
      }
      guard let name else { throw PreviewFilesError.invalidPath }
      if name == "." || name == ".." || (skipMarker && name == "removed") { continue }
      if result.count == maximum { return (result, true) }
      result.append(name)
    }
  }

  func clear(
    _ session: PreviewDirectory, expectedName: String? = nil,
    expectedIdentity: PreviewFileIdentity? = nil
  ) throws {
    let listing = try names(in: session.descriptor, maximum: 2)
    guard !listing.more else { throw PreviewFilesError.invalidPath }
    var files: [(String, stat)] = []
    for name in listing.values {
      guard Self.ownedLeaf(name), let info = try information(name, in: session.descriptor),
        info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600,
        info.st_size >= 0, info.st_size <= PreviewFiles.maximumBytes
      else { throw PreviewFilesError.invalidFile }
      files.append((name, info))
    }
    let payloads = files.filter { Self.payloadName($0.0) }
    guard payloads.count <= 1, files.count - payloads.count <= 1 else {
      throw PreviewFilesError.invalidFile
    }
    if let expectedName, payloads.contains(where: { $0.0 != expectedName }) {
      throw PreviewFilesError.fileChanged
    }
    if let expectedName, let expectedIdentity {
      if listing.values.isEmpty {
        try sync(session.descriptor)
        return
      }
      guard files.count == 1, files[0].0 == expectedName else {
        throw PreviewFilesError.fileChanged
      }
      guard try fileIdentity(expectedName, in: session.descriptor) == expectedIdentity else {
        throw PreviewFilesError.fileChanged
      }
    }
    // A crash between FileDownloader's link/unlink may leave exactly two owned
    // names for one inode. Only that complete two-link publication pair is safe.
    for (_, info) in files where info.st_nlink != 1 {
      guard files.count == 2, info.st_nlink == 2,
        files.filter({ Self.payloadName($0.0) }).count == 1,
        files.allSatisfy({
          $0.1.st_dev == info.st_dev && $0.1.st_ino == info.st_ino && $0.1.st_nlink == 2
        })
      else { throw PreviewFilesError.invalidFile }
    }
    for (name, _) in files {
      guard Darwin.unlinkat(session.descriptor, name, 0) == 0 else {
        throw PreviewFilesError.storage
      }
    }
    try sync(session.descriptor)
  }

  static func payloadName(_ name: String) -> Bool {
    guard name.hasPrefix("content.") else { return false }
    let suffix = name.dropFirst(8)
    return !suffix.isEmpty && suffix.utf8.count <= 16
      && suffix.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
  }

  private static func ownedLeaf(_ name: String) -> Bool {
    if payloadName(name) { return true }
    guard name.hasPrefix(".raiun-download-"), name.hasSuffix(".partial") else { return false }
    let id = String(name.dropFirst(16).dropLast(8))
    guard let uuid = UUID(uuidString: id) else { return false }
    return id == uuid.uuidString || id == uuid.uuidString.lowercased()
  }

  func sync(_ descriptor: Int32) throws {
    guard Darwin.fsync(descriptor) == 0 else { throw PreviewFilesError.storage }
  }

  private func protect(_ url: URL, descriptor: Int32, mode: mode_t) throws {
    guard Darwin.fchmod(descriptor, mode) == 0 else { throw PreviewFilesError.storage }
    #if os(iOS)
      do {
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
      } catch { throw PreviewFilesError.storage }
    #endif
  }
}
