import CryptoKit
import Darwin
import Foundation

/// Holds only ciphertext from the linked writer in a caller-owned private location.
public struct EncryptedCameraCiphertextStage: Sendable {
  private let selection: EncryptedCameraSelection
  let ciphertext: EncryptedVaultCiphertextStage

  public init(file: URL, selection: EncryptedCameraSelection) async throws {
    self.selection = selection
    ciphertext = try await EncryptedVaultCiphertextStage(
      file: file, plaintextSize: selection.file.size)
  }

  func isBound(to other: EncryptedCameraSelection) -> Bool {
    guard let name = selection.file.path.first, let otherName = other.file.path.first else {
      return false
    }
    return selection.file == other.file
      && name.utf8.elementsEqual(otherName.utf8)
      && selection.plan.matches(other.plan)
  }
}

/// Verifies the shape, metadata and digest of the ciphertext handed to the common writer.
struct EncryptedVaultCiphertextStage: Sendable {
  let url: URL
  let size: Int64
  let digest: Data
  private let source: UploadSource

  init(file: URL, plaintextSize: Int64) async throws {
    guard (1...EncryptedCameraSelection.maximumBytes).contains(plaintextSize) else {
      throw EncryptedCameraCreateError.invalidStage
    }
    let size = try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: plaintextSize)
    let source = try UploadSource(file, expectedLength: size)
    let digest = try await Self.hash(source.url, size: size, requireCurrent: {})
    try source.verify()
    self.url = source.url
    self.size = size
    self.digest = digest
    self.source = source
  }

  func verifyMetadata() throws { try source.verify() }

  func verifyDigest(requireCurrent: () async throws -> Void) async throws {
    try verifyMetadata()
    guard try await Self.hash(url, size: size, requireCurrent: requireCurrent) == digest else {
      throw EncryptedCameraCreateError.invalidStage
    }
    try verifyMetadata()
  }

  private static func hash(
    _ url: URL, size: Int64, requireCurrent: () async throws -> Void
  ) async throws -> Data {
    let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw EncryptedCameraCreateError.invalidStage }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_size == size,
      let header = try handle.read(upToCount: RcloneCryptFileFraming.headerSize)
    else { throw EncryptedCameraCreateError.invalidStage }
    _ = try RcloneCryptFileFraming.parseHeader(header)
    var digest = SHA256()
    digest.update(data: header)
    var remaining = size - Int64(header.count)
    while remaining > 0 {
      try Task.checkCancellation()
      try await requireCurrent()
      guard let chunk = try handle.read(upToCount: Int(min(remaining, 65_536))), !chunk.isEmpty
      else { throw EncryptedCameraCreateError.invalidStage }
      remaining -= Int64(chunk.count)
      digest.update(data: chunk)
    }
    guard try handle.read(upToCount: 1)?.isEmpty != false else {
      throw EncryptedCameraCreateError.invalidStage
    }
    return Data(digest.finalize())
  }
}
