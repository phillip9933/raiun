import Darwin
import Foundation
import RaiunCore

enum VaultPhotoOriginalReader {
  /// PhotoKit returns chunks, but the vault writer needs a seekable file and exact length.
  /// Borrow the read-only descriptor only for this call. It is closed before returning.
  @MainActor static func withOriginal<Result>(
    _ candidate: PhotoBackupOriginal, maximumBytes: Int64,
    current: @escaping @Sendable () -> Bool,
    consume: @MainActor (FileHandle, Int64) async throws -> Result
  ) async throws -> Result {
    try PhotoBackupOriginalReader.require(.full, current: current)
    return try await withSpool(maximumBytes: maximumBytes) { sink in
      try await PhotoBackupOriginalReader.read(candidate, expectedAccess: .full, current: current) {
        chunk in
        try PhotoBackupOriginalReader.require(.full, current: current)
        try sink(chunk)
      }
    } consume: { reader, length in
      try requireCurrent(candidate, current: current)
      return try await consume(reader, length)
    }
  }

  static func requireCurrent(
    _ candidate: PhotoBackupOriginal, current: @Sendable () -> Bool
  ) throws {
    try PhotoBackupOriginalReader.requireCurrent(candidate, expectedAccess: .full, current: current)
  }

  @MainActor static func withSpool<Result>(
    maximumBytes: Int64, temporaryRoot: URL = FileManager.default.temporaryDirectory,
    read: (_ sink: @escaping @Sendable (Data) throws -> Void) async throws -> Void,
    consume: @MainActor (FileHandle, Int64) async throws -> Result
  ) async throws -> Result {
    try Task.checkCancellation()
    guard maximumBytes > 0 else { throw UploadStagingError.sizeLimit }
    let budget: Int64
    do { budget = try VaultTransferStorage.budget(in: temporaryRoot) } catch {
      throw UploadStagingError.localStorage
    }
    let (reader, writer) = try openUnlinkedFile(in: temporaryRoot)
    defer { try? reader.close() }
    do {
      try await read { chunk in
        let offset: UInt64
        do { offset = try writer.offset() } catch { throw UploadStagingError.localStorage }
        let limit = UInt64(maximumBytes)
        guard offset <= limit, UInt64(chunk.count) <= limit - offset else {
          throw UploadStagingError.sizeLimit
        }
        guard
          VaultTransferStorage.fitsOriginalAndCiphertext(
            Int64(offset + UInt64(chunk.count)), budget: budget)
        else { throw UploadStagingError.localStorage }
        do { try writer.write(contentsOf: chunk) } catch { throw UploadStagingError.localStorage }
      }
    } catch {
      try? writer.close()
      throw error
    }
    do { try writer.close() } catch { throw UploadStagingError.localStorage }
    try Task.checkCancellation()
    let length = Int64(try fileInfo(reader).st_size)
    guard length > 0, length <= maximumBytes else {
      throw PhotoBackupResourceReadError.originalUnavailable
    }
    return try await consume(reader, length)
  }

  static func openUnlinkedFile(in root: URL) throws -> (FileHandle, FileHandle) {
    let manager = FileManager.default
    let directory = root.appendingPathComponent(
      "vault-photo-" + UUID().uuidString, isDirectory: true)
    do {
      try manager.createDirectory(
        at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
    } catch { throw UploadStagingError.localStorage }
    defer { try? manager.removeItem(at: directory) }
    let empty = directory.appendingPathComponent("original", isDirectory: false)
    do {
      try Data().write(to: empty, options: [.withoutOverwriting, .completeFileProtection])
      try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: empty.path)
      let attributes = try manager.attributesOfItem(atPath: empty.path)
      let protection = attributes[.protectionKey]
      guard
        (protection as? FileProtectionType) == .complete
          || (protection as? String) == FileProtectionType.complete.rawValue
      else {
        throw UploadStagingError.localStorage
      }
      let reader = try open(empty, flags: O_RDONLY)
      let writer = try open(empty, flags: O_WRONLY)
      // Remove the name before writing any plaintext. A crash can leave only an empty file.
      try manager.removeItem(at: directory)
      let input = try fileInfo(reader)
      let output = try fileInfo(writer)
      guard input.st_dev == output.st_dev, input.st_ino == output.st_ino, input.st_size == 0 else {
        throw UploadStagingError.localStorage
      }
      return (reader, writer)
    } catch { throw UploadStagingError.localStorage }
  }

  private static func open(_ file: URL, flags: Int32) throws -> FileHandle {
    let descriptor = Darwin.open(file.path, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard descriptor >= 0 else { throw UploadStagingError.localStorage }
    return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
  }

  private static func fileInfo(_ handle: FileHandle) throws -> stat {
    var info = stat()
    guard fstat(handle.fileDescriptor, &info) == 0, info.st_nlink == 0, info.st_uid == geteuid(),
      info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600
    else { throw UploadStagingError.localStorage }
    return info
  }
}
