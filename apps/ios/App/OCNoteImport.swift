import Darwin
import Foundation
import Synchronization
import UniformTypeIdentifiers

enum OCNoteImportError: Error, Equatable {
  case invalidSelection
  case permissionDenied
  case providerUnavailable
  case invalidFile
  case tooLarge
  case invalidUTF8
}

enum OCNoteImport {
  static let maximumBytes = 262_144
  private static let noteType = UTType(filenameExtension: "ocnote", conformingTo: .data)

  static var pickerContentTypes: [UTType] {
    [noteType, .json, .data].compactMap { $0 }
  }

  struct Provider: Sendable {
    let startAccess: @Sendable (URL) -> Bool
    let stopAccess: @Sendable (URL) -> Void
    let coordinate: @Sendable (URL, @escaping @Sendable (URL) -> Void) -> Bool

    static let system = Self(
      startAccess: { $0.startAccessingSecurityScopedResource() },
      stopAccess: { $0.stopAccessingSecurityScopedResource() },
      coordinate: { url, accessor in
        var error: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
          readingItemAt: url, options: .withoutChanges, error: &error, byAccessor: accessor)
        return error == nil
      })
  }

  /// The owner binds these checks to one picker attempt and retains its task until it settles.
  /// The worker check must observe revocation while the main actor is absent or replaced.
  @MainActor
  static func read(
    selection: [URL],
    requireCurrentScene: @MainActor () throws -> Void,
    requireCurrentAttempt: @escaping @Sendable () throws -> Void
  ) async throws -> Data {
    try Task.checkCancellation()
    try requireCurrentScene()
    let worker = Task.detached(priority: .userInitiated) {
      try readSelection(
        selection, provider: .system, requireCurrent: requireCurrentAttempt)
    }
    let result = await withTaskCancellationHandler {
      await worker.result
    } onCancel: {
      worker.cancel()
    }
    try Task.checkCancellation()
    try requireCurrentAttempt()
    try requireCurrentScene()
    return try result.get()
  }

  static func readSelection(
    _ selection: [URL], provider: Provider,
    requireCurrent: @escaping @Sendable () throws -> Void
  ) throws -> Data {
    let check: @Sendable () throws -> Void = {
      try Task.checkCancellation()
      try requireCurrent()
    }
    try check()
    guard selection.count == 1, let selected = selection.first else {
      throw OCNoteImportError.invalidSelection
    }
    try validateURL(selected)
    try check()
    guard provider.startAccess(selected) else { throw OCNoteImportError.permissionDenied }
    defer { provider.stopAccess(selected) }

    try check()
    _ = try regularPathInfo(selected)
    let result = CoordinatedResult()
    let coordinated = provider.coordinate(selected) { accessor in
      result.value.withLock { output in
        guard output == nil else {
          output = .failure(OCNoteImportError.providerUnavailable)
          return
        }
        output = Result {
          try check()
          return try readFile(accessor, requireCurrent: check)
        }
      }
    }
    try check()
    guard coordinated, let output = result.value.withLock({ $0 }) else {
      throw OCNoteImportError.providerUnavailable
    }
    return try output.get()
  }

  private final class CoordinatedResult: Sendable {
    let value = Mutex<Result<Data, any Error>?>(nil)
  }

  static func validateBytes(_ bytes: Data) throws {
    guard bytes.count <= maximumBytes else { throw OCNoteImportError.tooLarge }
    guard !bytes.starts(with: [0xEF, 0xBB, 0xBF]),
      String(data: bytes, encoding: .utf8) != nil
    else { throw OCNoteImportError.invalidUTF8 }
  }

  private static func validateURL(_ url: URL) throws {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      url.baseURL == nil, components.scheme == "file",
      components.host == nil || components.host == "",
      components.user == nil, components.password == nil, components.port == nil,
      components.query == nil, components.fragment == nil,
      components.percentEncodedPath.hasPrefix("/"), !url.hasDirectoryPath
    else { throw OCNoteImportError.invalidSelection }
    let parts = components.percentEncodedPath.dropFirst().split(
      separator: "/", omittingEmptySubsequences: false)
    for part in parts {
      guard let segment = part.removingPercentEncoding, !segment.isEmpty,
        segment != ".", segment != "..",
        !segment.contains("/"), !segment.contains("\\"),
        !segment.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      else { throw OCNoteImportError.invalidSelection }
    }
    guard url.pathExtension.lowercased() == "ocnote",
      !url.deletingPathExtension().lastPathComponent.isEmpty
    else { throw OCNoteImportError.invalidSelection }
  }

  private static func withFileSystemPath<T>(
    _ url: URL, _ body: (UnsafePointer<CChar>) -> T
  ) throws -> T {
    // Darwin may spell its system data root /var. Keep the exact grant and
    // coordinator URLs, and use the fixed system spelling for no-follow syscalls.
    let fileURL = url.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + url.path) : url
    return try fileURL.withUnsafeFileSystemRepresentation { path in
      guard let path else { throw OCNoteImportError.invalidFile }
      return body(path)
    }
  }

  private static func regularPathInfo(_ url: URL) throws -> stat {
    var info = stat()
    let status = try withFileSystemPath(url) { path in
      Darwin.fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY)
    }
    guard status == 0, info.st_mode & S_IFMT == S_IFREG else {
      throw OCNoteImportError.invalidFile
    }
    return info
  }

  private static func readFile(
    _ url: URL, requireCurrent: () throws -> Void
  ) throws -> Data {
    try validateURL(url)
    let checkedPath = try regularPathInfo(url)

    var metadataURL = url
    metadataURL.removeAllCachedResourceValues()
    let attributes = try? metadataURL.resourceValues(forKeys: [
      .isRegularFileKey, .isPackageKey, .isSymbolicLinkKey, .contentTypeKey,
    ])
    guard let attributes, attributes.isRegularFile == true, attributes.isPackage == false,
      attributes.isSymbolicLink == false, let type = attributes.contentType,
      type == noteType || type == .data || type.conforms(to: .json)
    else { throw OCNoteImportError.invalidFile }

    try requireCurrent()
    let descriptor = try withFileSystemPath(url) { path in
      // The whole-path flag includes the leaf. Darwin rejects combining both modes.
      Darwin.open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
    }
    guard descriptor >= 0 else { throw OCNoteImportError.invalidFile }
    defer { _ = Darwin.close(descriptor) }

    var original = stat()
    guard Darwin.fstat(descriptor, &original) == 0, original.st_mode & S_IFMT == S_IFREG,
      original.st_dev == checkedPath.st_dev, original.st_ino == checkedPath.st_ino,
      original.st_size >= 0
    else { throw OCNoteImportError.invalidFile }
    guard original.st_size <= maximumBytes else { throw OCNoteImportError.tooLarge }

    var bytes = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while true {
      try requireCurrent()
      let remaining = maximumBytes + 1 - bytes.count
      let count = buffer.withUnsafeMutableBytes {
        Darwin.read(descriptor, $0.baseAddress, min(remaining, $0.count))
      }
      if count < 0 {
        guard errno == EINTR else { throw OCNoteImportError.invalidFile }
        continue
      }
      if count == 0 { break }
      guard count < remaining else { throw OCNoteImportError.tooLarge }
      bytes.append(contentsOf: buffer.prefix(count))
    }

    var final = stat()
    guard Darwin.fstat(descriptor, &final) == 0,
      final.st_size == original.st_size, final.st_size == bytes.count,
      final.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
      final.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
      final.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
      final.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec
    else { throw OCNoteImportError.invalidFile }
    let finalPath = try regularPathInfo(url)
    guard finalPath.st_dev == final.st_dev, finalPath.st_ino == final.st_ino else {
      throw OCNoteImportError.invalidFile
    }
    try validateBytes(bytes)
    try requireCurrent()
    return bytes
  }
}
