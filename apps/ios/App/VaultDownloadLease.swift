#if RAIUN_VAULT_LINKED
  import Darwin
  import Foundation
  import RaiunCore

  /// All scenes for this account share one resumable ciphertext slot.
  /// The nonblocking file lock is released by the kernel on process exit.
  struct VaultDownloadLease: Sendable {
    let checkpoint: URL
    let result: URL
    private let lock: FileHandle

    init(directory: URL, key: String) throws {
      guard EncryptedCameraUploadID(pendingKey: key) != nil else {
        throw LocalStorageError.unavailable
      }
      let url = directory.appendingPathComponent("active.lock")
      let path = url.path.hasPrefix("/var/") ? "/private" + url.path : url.path
      let flags = O_RDWR | O_NONBLOCK | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_CREAT
      let fd = Darwin.open(path, flags, 0o600)
      guard fd >= 0 else { throw LocalStorageError.unavailable }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      do {
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_nlink == 1, info.st_uid == geteuid(), info.st_size == 0,
          info.st_mode & 0o077 == 0
        else { throw LocalStorageError.unavailable }
        checkpoint = directory.appendingPathComponent(key + ".partial")
        result = directory.appendingPathComponent(key + ".received")
        // Keep only the selected version. Never follow a symlink or sweep an
        // unknown name. A fully received file is untrusted until authenticated.
        for item in try FileManager.default.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: [])
        {
          guard ["partial", "received"].contains(item.pathExtension),
            EncryptedCameraUploadID(pendingKey: item.deletingPathExtension().lastPathComponent)
              != nil,
            item.lastPathComponent != checkpoint.lastPathComponent
          else { continue }
          var existing = stat()
          guard Darwin.lstat(item.path, &existing) == 0, existing.st_mode & S_IFMT == S_IFREG,
            existing.st_nlink == 1, existing.st_uid == geteuid(),
            Darwin.unlink(item.path) == 0
          else { throw LocalStorageError.unavailable }
        }
        lock = handle
      } catch {
        try? handle.close()
        throw error
      }
    }

    func release() { try? lock.close() }
  }
#endif
