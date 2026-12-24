import Darwin
import Foundation
import RaiunCore
import Synchronization

enum OCNoteExportError: Error, Equatable {
  case invalidName
  case invalidFolder
  case permissionDenied
  case providerUnavailable
  case stageUnavailable
  case destinationExists
  case exclusivePublishUnavailable
  case publishUncertain
  case cleanupFailed(publishMayHaveOccurred: Bool)
}

enum OCNoteExport {
  static func textSuffix(for filename: String) -> String? {
    let suffix = (filename as NSString).pathExtension.lowercased()
    return ["txt", "md", "markdown"].contains(suffix) ? suffix : nil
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
          writingItemAt: url, options: [], error: &error, byAccessor: accessor)
        return error == nil
      })
  }

  private enum Content: Sendable {
    case note(Data)
    case text(TextEditorDocument)

    func validatedBytes(basename: String) throws -> Data {
      switch self {
      case .note(let bytes):
        try validateName(basename, suffix: ".ocnote")
        try OCNoteImport.validateBytes(bytes)
        return bytes
      case .text(let document):
        guard let suffix = textSuffix(for: document.item.name) else {
          throw OCNoteExportError.invalidName
        }
        try validateName(basename, suffix: "." + suffix)
        // The typed document admits only bounded, strictly decoded UTF-8. Replacing text
        // retains its encoding mark and scalar/newline bytes without rebasing its metadata.
        let checked = try document.replacingText(document.text)
        guard checked.encodedBytes == document.encodedBytes else {
          throw TextEditorError.malformedUTF8
        }
        return document.encodedBytes
      }
    }
  }

  /// Copy the exact reviewed ordinary TXT/Markdown snapshot; never writes a server file.
  @MainActor
  static func saveText(
    document: TextEditorDocument, basename: String, selection: [URL],
    requireCurrentScene: @MainActor () throws -> Void,
    requireCurrentAttempt: @escaping @Sendable () throws -> Void
  ) async throws -> String {
    try await saveContent(
      .text(document), basename: basename, selection: selection,
      requireCurrentScene: requireCurrentScene, requireCurrentAttempt: requireCurrentAttempt)
  }

  /// Bind these checks to the exact reviewed document snapshot and active scene.
  /// Keep the task in the owner’s drain until the provider write has settled.
  @MainActor
  static func save(
    bytes: Data, basename: String, selection: [URL],
    requireCurrentScene: @MainActor () throws -> Void,
    requireCurrentAttempt: @escaping @Sendable () throws -> Void
  ) async throws -> String {
    try await saveContent(
      .note(bytes), basename: basename, selection: selection,
      requireCurrentScene: requireCurrentScene, requireCurrentAttempt: requireCurrentAttempt)
  }

  @MainActor
  private static func saveContent(
    _ content: Content, basename: String, selection: [URL],
    requireCurrentScene: @MainActor () throws -> Void,
    requireCurrentAttempt: @escaping @Sendable () throws -> Void
  ) async throws -> String {
    try Task.checkCancellation()
    try requireCurrentScene()
    let worker = Task.detached(priority: .userInitiated) {
      try saveContentSelection(
        content, basename: basename, selection: selection, provider: .system,
        requireCurrent: requireCurrentAttempt)
    }
    let result = await withTaskCancellationHandler {
      await worker.result
    } onCancel: {
      worker.cancel()
    }
    let saved = try result.get()
    do {
      try Task.checkCancellation()
      try requireCurrentAttempt()
      try requireCurrentScene()
    } catch {
      throw OCNoteExportError.publishUncertain
    }
    return saved
  }

  static func saveSelection(
    bytes: Data, basename: String, selection: [URL], provider: Provider,
    requireCurrent: @escaping @Sendable () throws -> Void
  ) throws -> String {
    try saveContentSelection(
      .note(bytes), basename: basename, selection: selection, provider: provider,
      requireCurrent: requireCurrent)
  }

  static func saveTextSelection(
    document: TextEditorDocument, basename: String, selection: [URL], provider: Provider,
    requireCurrent: @escaping @Sendable () throws -> Void
  ) throws -> String {
    try saveContentSelection(
      .text(document), basename: basename, selection: selection, provider: provider,
      requireCurrent: requireCurrent)
  }

  private static func saveContentSelection(
    _ content: Content, basename: String, selection: [URL], provider: Provider,
    requireCurrent: @escaping @Sendable () throws -> Void
  ) throws -> String {
    let check: @Sendable () throws -> Void = {
      try Task.checkCancellation()
      try requireCurrent()
    }
    try check()
    let bytes = try content.validatedBytes(basename: basename)
    return try publish(
      .bytes(bytes), basename: basename, selection: selection,
      provider: provider, check: check)
  }

  private enum Payload: Sendable {
    case bytes(Data)
    #if RAIUN_VAULT_LINKED
      case authenticated(FileHandle, Int)
    #endif

    var count: Int {
      switch self {
      case .bytes(let data): data.count
      #if RAIUN_VAULT_LINKED
        case .authenticated(_, let size): size
      #endif
      }
    }
  }

  /// One explicit native Files grant. Never reopen it as a bookmark or replace its inode.
  struct OrdinaryDestination: Sendable {
    let folder: URL
    private let expected: Identity

    static func supports(_ name: String) -> Bool {
      (try? validateName(name, suffix: "")) != nil
    }

    init(folder: URL, provider: Provider = .system) throws {
      let path = try folderPath(folder)
      guard provider.startAccess(folder) else { throw OCNoteExportError.permissionDenied }
      defer { provider.stopAccess(folder) }
      expected = try folderIdentity(at: path)
      self.folder = folder
    }

    func save(
      _ bytes: Data, name: String, provider: Provider = .system,
      requireCurrent: @escaping @Sendable () throws -> Void
    ) throws {
      try requireCurrent()
      try validateName(name, suffix: "")
      guard bytes.count <= OrdinaryFileCopyReader.maximumBytes
      else { throw OCNoteExportError.stageUnavailable }
      _ = try publish(
        .bytes(bytes), basename: name, selection: [folder], provider: provider, original: expected,
        check: {
          try Task.checkCancellation()
          try requireCurrent()
        })
    }
  }

  #if RAIUN_VAULT_LINKED
    /// Capture the selected provider directory before the vault read. Reject
    /// a different coordinated directory when publication eventually starts.
    struct VaultDestination: Sendable {
      static func supports(_ name: String) -> Bool {
        (try? validateName(name, suffix: "")) != nil
      }

      fileprivate let folder: URL
      fileprivate let expected: Identity
      fileprivate let name: String

      init(folder: URL, name: String, provider: Provider = .system) throws {
        try validateName(name, suffix: "")
        let path = try folderPath(folder)
        guard provider.startAccess(folder) else { throw OCNoteExportError.permissionDenied }
        defer { provider.stopAccess(folder) }
        expected = try folderIdentity(at: path)
        self.folder = folder
        self.name = name
      }

      /// Only called after the complete object has authenticated. Use positional
      /// reads from the unlinked device file, never an external plaintext URL.
      func save(
        _ reader: FileHandle, length: Int64, provider: Provider = .system,
        check: @escaping @Sendable () throws -> Void
      ) throws {
        try check()
        var info = stat()
        guard (1...EncryptedCameraSelection.maximumBytes).contains(length),
          Darwin.fstat(reader.fileDescriptor, &info) == 0,
          info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 0,
          info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600, info.st_size == length
        else { throw OCNoteExportError.stageUnavailable }
        _ = try publish(
          .authenticated(reader, Int(length)), basename: name, selection: [folder],
          provider: provider, original: expected, check: check)
      }
    }
  #endif

  private static func publish(
    _ bytes: Payload, basename: String, selection: [URL], provider: Provider,
    original: Identity? = nil,
    check: @escaping @Sendable () throws -> Void
  ) throws -> String {
    guard selection.count == 1, let selected = selection.first else {
      throw OCNoteExportError.invalidFolder
    }
    let selectedPath = try folderPath(selected)
    try check()
    guard provider.startAccess(selected) else { throw OCNoteExportError.permissionDenied }
    defer { provider.stopAccess(selected) }

    try check()
    let expected = try folderIdentity(at: selectedPath)
    guard original == nil || original == expected else { throw OCNoteExportError.invalidFolder }
    let result = CoordinatedResult()
    let coordinated = provider.coordinate(selected) { accessor in
      result.value.withLock { output in
        guard output == nil else {
          if case .some(.success) = output {
            output = .failure(OCNoteExportError.publishUncertain)
          }
          return
        }
        output = Result {
          try check()
          let path = try folderPath(accessor)
          try writeCopy(
            bytes, basename: basename, directoryPath: path, expected: expected, check: check)
        }
      }
    }
    guard let outcome = result.value.withLock({ $0 }) else {
      try check()
      throw OCNoteExportError.providerUnavailable
    }
    try outcome.get()
    do {
      guard coordinated else { throw OCNoteExportError.publishUncertain }
      try check()
    } catch {
      throw OCNoteExportError.publishUncertain
    }
    return basename
  }

  private final class CoordinatedResult: Sendable {
    let value = Mutex<Result<Void, any Error>?>(nil)
  }

  fileprivate struct Identity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t

    init(_ value: stat) {
      device = value.st_dev
      inode = value.st_ino
    }
  }

  private static func validateName(_ name: String, suffix: String) throws {
    guard suffix.isEmpty || name.lowercased().hasSuffix(suffix),
      name.utf8.count <= Int(NAME_MAX), !name.hasPrefix("."),
      name == name.trimmingCharacters(in: .whitespacesAndNewlines),
      !name.dropLast(suffix.count).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !name.contains("/"), !name.contains("\\"), !name.contains(":"),
      !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else { throw OCNoteExportError.invalidName }
  }

  private static func folderPath(_ url: URL) throws -> URL {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      url.baseURL == nil, components.scheme == "file",
      components.host == nil || components.host == "",
      components.user == nil, components.password == nil, components.port == nil,
      components.query == nil, components.fragment == nil,
      components.percentEncodedPath.hasPrefix("/")
    else { throw OCNoteExportError.invalidFolder }
    var parts = components.percentEncodedPath.dropFirst().split(
      separator: "/", omittingEmptySubsequences: false)
    if parts.last?.isEmpty == true { parts.removeLast() }
    guard !parts.isEmpty else { throw OCNoteExportError.invalidFolder }
    for part in parts {
      guard let segment = part.removingPercentEncoding, !segment.isEmpty,
        segment != ".", segment != "..", !segment.contains("/"), !segment.contains("\\"),
        !segment.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      else { throw OCNoteExportError.invalidFolder }
    }
    // Only the fixed Darwin system spelling changes for no-follow syscalls.
    return url.path.hasPrefix("/var/")
      ? URL(fileURLWithPath: "/private" + url.path, isDirectory: true)
      : url
  }

  private static func folderIdentity(at path: URL) throws -> Identity {
    var value = stat()
    let status = path.withUnsafeFileSystemRepresentation { path in
      guard let path else { return Int32(-1) }
      return Darwin.fstatat(AT_FDCWD, path, &value, AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY)
    }
    guard status == 0, value.st_mode & S_IFMT == S_IFDIR else {
      throw OCNoteExportError.invalidFolder
    }
    return Identity(value)
  }

  private static func writeCopy(
    _ bytes: Payload, basename: String, directoryPath: URL,
    expected: Identity, check: () throws -> Void
  ) throws {
    let directory = directoryPath.withUnsafeFileSystemRepresentation { path in
      guard let path else { return Int32(-1) }
      return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    }
    guard directory >= 0 else { throw OCNoteExportError.invalidFolder }
    defer { _ = Darwin.close(directory) }

    var folder = stat()
    guard Darwin.fstat(directory, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR,
      Identity(folder) == expected, try folderIdentity(at: directoryPath) == expected
    else { throw OCNoteExportError.invalidFolder }

    try check()
    let stagingName = ".raiun-\(UUID().uuidString).partial"
    let stage = Darwin.openat(
      directory, stagingName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
    guard stage >= 0 else { throw OCNoteExportError.stageUnavailable }
    defer { _ = Darwin.close(stage) }

    var created = stat()
    guard Darwin.fstat(stage, &created) == 0,
      created.st_mode & S_IFMT == S_IFREG, created.st_nlink == 1
    else {
      // A name alone does not authorize cleanup.
      throw OCNoteExportError.cleanupFailed(publishMayHaveOccurred: false)
    }
    let identity = Identity(created)
    var publishMayHaveOccurred = false
    do {
      switch bytes {
      case .bytes(let data): try write(data, to: stage, check: check)
      #if RAIUN_VAULT_LINKED
        case .authenticated(let handle, let length):
          var buffer = Data(count: 64 * 1_024)
          defer { buffer.resetBytes(in: 0..<buffer.count) }
          var offset = 0
          while offset < length {
            try check()
            let count = buffer.withUnsafeMutableBytes { raw in
              Darwin.pread(
                handle.fileDescriptor, raw.baseAddress, min(raw.count, length - offset),
                off_t(offset))
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw OCNoteExportError.stageUnavailable }
            try write(buffer.prefix(count), to: stage, check: check)
            offset += count
          }
      #endif
      }
      guard Darwin.fsync(stage) == 0 else { throw OCNoteExportError.stageUnavailable }
      var staged = stat()
      guard Darwin.fstat(stage, &staged) == 0, Identity(staged) == identity,
        staged.st_nlink == 1, staged.st_size == bytes.count,
        staged.st_mode & 0o077 == 0,
        matches(stagingName, in: directory, identity: identity, size: bytes.count)
      else { throw OCNoteExportError.stageUnavailable }
      guard try folderIdentity(at: directoryPath) == expected else {
        throw OCNoteExportError.invalidFolder
      }
      try check()

      // Same-directory publication with no replacement, including filesystem-equivalent names.
      if Darwin.linkat(directory, stagingName, directory, basename, 0) != 0 {
        switch errno {
        case EEXIST: throw OCNoteExportError.destinationExists
        case ENOTSUP, EXDEV, EPERM, EACCES: throw OCNoteExportError.exclusivePublishUnavailable
        default:
          publishMayHaveOccurred = true
          throw OCNoteExportError.publishUncertain
        }
      }
      publishMayHaveOccurred = true
      guard matches(basename, in: directory, identity: identity, size: bytes.count) else {
        throw OCNoteExportError.publishUncertain
      }
    } catch {
      try removeStage(
        stagingName, in: directory, identity: identity, published: publishMayHaveOccurred)
      throw error
    }

    try removeStage(stagingName, in: directory, identity: identity, published: true)
    do {
      guard Darwin.fsync(directory) == 0,
        try folderIdentity(at: directoryPath) == expected,
        matches(basename, in: directory, identity: identity, size: bytes.count)
      else { throw OCNoteExportError.publishUncertain }
      try check()
    } catch {
      throw OCNoteExportError.publishUncertain
    }
  }

  private static func write(_ data: Data, to descriptor: Int32, check: () throws -> Void) throws {
    try data.withUnsafeBytes { buffer in
      guard let start = buffer.baseAddress else { return }
      var offset = 0
      while offset < buffer.count {
        try check()
        let count = Darwin.write(
          descriptor, start.advanced(by: offset), min(16_384, buffer.count - offset))
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw OCNoteExportError.stageUnavailable }
        offset += count
      }
    }
  }

  private static func matches(
    _ name: String, in directory: Int32, identity: Identity, size: Int? = nil
  ) -> Bool {
    var value = stat()
    guard Darwin.fstatat(directory, name, &value, AT_SYMLINK_NOFOLLOW) == 0,
      value.st_mode & S_IFMT == S_IFREG, Identity(value) == identity
    else { return false }
    return size.map { value.st_size == $0 } ?? true
  }

  private static func removeStage(
    _ name: String, in directory: Int32, identity: Identity, published: Bool
  ) throws {
    guard matches(name, in: directory, identity: identity),
      Darwin.unlinkat(directory, name, 0) == 0
    else { throw OCNoteExportError.cleanupFailed(publishMayHaveOccurred: published) }
  }
}
