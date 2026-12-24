#if RAIUN_VAULT_LINKED
  import Darwin
  import Foundation
  import RaiunCore
  import Synchronization

  enum VaultImportSourceError: Error, Equatable {
    case invalidSelection, permissionDenied, providerUnavailable, changedSource
    case emptyFile, tooLarge, invalidStage
  }

  /// A single Files selection. Keep the grant URL exactly as the picker returned it.
  struct VaultImportSource: Sendable {
    private let url: URL
    let label: String

    init(url: URL) throws {
      try Self.validateURL(url)
      self.url = url
      label = url.lastPathComponent
    }

    func encrypt(
      to ciphertext: URL, owner: VaultCodecOwner, scope: VaultCodecScope,
      requireCurrent: @escaping @Sendable () async throws -> Void
    ) async throws -> Int64 {
      try await encrypt(
        to: ciphertext, provider: .system, requireCurrent: requireCurrent
      ) { descriptor, length, destination in
        try await owner.encryptFile(
          descriptor, expectedLength: length, to: destination, scope: scope)
      }
    }

    // The picker and codec are the only platform boundaries. The caller owns
    // the private ciphertext directory and removes it on every outcome.
    func encrypt(
      to ciphertext: URL, provider: OCNoteImport.Provider,
      requireCurrent: @escaping @Sendable () async throws -> Void,
      encryptFile: @escaping @Sendable (Int32, Int64, URL) async throws -> Int64
    ) async throws -> Int64 {
      try await Self.checkCurrent(requireCurrent)
      let worker = Task.detached(priority: .userInitiated) {
        try await Self.checkCurrent(requireCurrent)
        let stage = try Stage(ciphertext)
        guard provider.startAccess(url) else { throw VaultImportSourceError.permissionDenied }
        defer { provider.stopAccess(url) }

        try await Self.checkCurrent(requireCurrent)
        let original = try openOriginal(provider)
        defer { try? original.handle.close() }
        try await Self.checkCurrent(requireCurrent)
        try original.requireUnchanged(selection: url)
        let length = original.version.size
        guard length > 0 else { throw VaultImportSourceError.emptyFile }
        guard length <= EncryptedCameraSelection.maximumBytes else {
          throw VaultImportSourceError.tooLarge
        }
        let expected = try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: length)
        try stage.requireNew()
        try VaultTransferStorage.requireSpace(
          for: expected, in: stage.output.deletingLastPathComponent())
        let written = try await encryptFile(original.handle.fileDescriptor, length, stage.output)
        try await Self.checkCurrent(requireCurrent)
        try original.requireUnchanged(selection: url)
        guard written == expected else { throw VaultImportSourceError.invalidStage }
        try stage.protectAndVerify(size: expected)
        try await Self.checkCurrent(requireCurrent)
        try original.requireUnchanged(selection: url)
        try Task.checkCancellation()
        return length
      }
      let result = await withTaskCancellationHandler {
        await worker.result
      } onCancel: {
        worker.cancel()
      }
      try await Self.checkCurrent(requireCurrent)
      return try result.get()
    }

    private static func checkCurrent(_ requireCurrent: @Sendable () async throws -> Void)
      async throws
    {
      try Task.checkCancellation()
      try await requireCurrent()
      try Task.checkCancellation()
    }

    private func openOriginal(_ provider: OCNoteImport.Provider) throws -> Original {
      let result = Mutex<Result<Original, any Error>?>(nil)
      let coordinated = provider.coordinate(url) { accessor in
        result.withLock { output in
          guard output == nil else {
            output = .failure(VaultImportSourceError.providerUnavailable)
            return
          }
          output = Result {
            try Task.checkCancellation()
            return try Original(selection: url, accessor: accessor)
          }
        }
      }
      try Task.checkCancellation()
      guard coordinated, let output = result.withLock({ $0 }) else {
        throw VaultImportSourceError.providerUnavailable
      }
      return try output.get()
    }

    private struct Original: Sendable {
      let accessor: URL
      let handle: FileHandle
      let version: FileVersion

      init(selection: URL, accessor: URL) throws {
        try VaultImportSource.validateURL(accessor)
        let selected = try Self.regularFile(at: selection)
        guard selected == (try Self.regularFile(at: accessor)) else {
          throw VaultImportSourceError.changedSource
        }
        let descriptor = try VaultImportSource.withPath(accessor) {
          Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw VaultImportSourceError.changedSource }
        self.accessor = accessor
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        version = selected
        try requireUnchanged(selection: selection)
      }

      func requireUnchanged(selection: URL) throws {
        var info = stat()
        guard Darwin.fstat(handle.fileDescriptor, &info) == 0, FileVersion(info) == version,
          try Self.regularFile(at: selection) == version,
          try Self.regularFile(at: accessor) == version
        else { throw VaultImportSourceError.changedSource }
      }

      private static func regularFile(at url: URL) throws -> FileVersion {
        guard let state = try VaultImportSource.pathInfo(url),
          state.mode & UInt32(S_IFMT) == UInt32(S_IFREG), state.size >= 0
        else { throw VaultImportSourceError.changedSource }
        return state
      }
    }

    private struct Stage: Sendable {
      let output: URL
      private let parent: URL
      private let parentVersion: FileVersion

      init(_ output: URL) throws {
        try VaultImportSource.validateURL(output)
        let parent = output.deletingLastPathComponent()
        let temp = VaultImportSource.systemPath(FileManager.default.temporaryDirectory)
        let components = VaultImportSource.systemPath(parent).pathComponents.map { Data($0.utf8) }
        let tempComponents = temp.pathComponents.map { Data($0.utf8) }
        guard components.count > tempComponents.count, components.starts(with: tempComponents),
          let directory = try VaultImportSource.pathInfo(parent),
          directory.mode & UInt32(S_IFMT) == UInt32(S_IFDIR),
          directory.mode & 0o777 == 0o700, directory.owner == geteuid()
        else { throw VaultImportSourceError.invalidStage }
        try Self.requireCompleteProtection(parent)
        self.output = output
        self.parent = parent
        parentVersion = directory
      }

      func requireNew() throws {
        try requireParent()
        guard try VaultImportSource.pathInfo(output) == nil else {
          throw VaultImportSourceError.invalidStage
        }
      }

      func protectAndVerify(size: Int64) throws {
        try requireParent()
        guard let before = try VaultImportSource.pathInfo(output),
          before.mode & UInt32(S_IFMT) == UInt32(S_IFREG), before.linkCount == 1,
          before.owner == geteuid(), before.size == size
        else { throw VaultImportSourceError.invalidStage }
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o600, .protectionKey: FileProtectionType.complete],
          ofItemAtPath: output.path)
        try Self.requireCompleteProtection(output)
        try requireParent()
        guard let after = try VaultImportSource.pathInfo(output),
          before.sameIdentity(as: after), after.size == size, after.mode & 0o777 == 0o600,
          after.mode & UInt32(S_IFMT) == UInt32(S_IFREG), after.linkCount == 1,
          before.modifiedSeconds == after.modifiedSeconds,
          before.modifiedNanos == after.modifiedNanos
        else { throw VaultImportSourceError.invalidStage }
      }

      private func requireParent() throws {
        guard let now = try VaultImportSource.pathInfo(parent), parentVersion.sameIdentity(as: now),
          now.mode == parentVersion.mode
        else { throw VaultImportSourceError.invalidStage }
        try Self.requireCompleteProtection(parent)
      }

      private static func requireCompleteProtection(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let protection = attributes[.protectionKey]
        guard
          (protection as? FileProtectionType) == .complete
            || (protection as? String) == FileProtectionType.complete.rawValue
        else { throw VaultImportSourceError.invalidStage }
      }
    }

    private struct FileVersion: Equatable, Sendable {
      let device: Int64
      let inode: UInt64
      let size: Int64
      let mode: UInt32
      let owner: uid_t
      let linkCount: UInt64
      let modifiedSeconds: Int
      let modifiedNanos: Int
      let changedSeconds: Int
      let changedNanos: Int

      init(_ info: stat) {
        device = Int64(info.st_dev)
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        mode = UInt32(info.st_mode)
        owner = info.st_uid
        linkCount = UInt64(info.st_nlink)
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
      }

      func sameIdentity(as other: Self) -> Bool {
        device == other.device && inode == other.inode && owner == other.owner
      }
    }

    private static func validateURL(_ url: URL) throws {
      guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
        url.baseURL == nil, parts.scheme == "file", parts.host == nil || parts.host == "",
        parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil,
        parts.fragment == nil, parts.percentEncodedPath.hasPrefix("/"), !url.hasDirectoryPath
      else { throw VaultImportSourceError.invalidSelection }
      for part in parts.percentEncodedPath.dropFirst().split(
        separator: "/", omittingEmptySubsequences: false)
      {
        guard let name = part.removingPercentEncoding, !name.isEmpty, name != ".", name != "..",
          !name.contains("/"), !name.contains("\\"),
          !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw VaultImportSourceError.invalidSelection }
      }
    }

    private static func systemPath(_ url: URL) -> URL {
      // /var is a system alias on Darwin. All other symlinks remain rejected.
      url.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + url.path) : url
    }

    private static func withPath<T>(
      _ url: URL, _ body: (UnsafePointer<CChar>) -> T
    ) throws -> T {
      try systemPath(url).withUnsafeFileSystemRepresentation { path in
        guard let path else { throw VaultImportSourceError.invalidSelection }
        return body(path)
      }
    }

    private static func pathInfo(_ url: URL) throws -> FileVersion? {
      var info = stat()
      let result = try withPath(url) {
        let status = Darwin.fstatat(
          AT_FDCWD, $0, &info, AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY)
        return (status, errno)
      }
      if result.0 == 0 { return FileVersion(info) }
      if result.1 == ENOENT { return nil }
      throw VaultImportSourceError.changedSource
    }
  }
#endif
