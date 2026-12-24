import Darwin
import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class VaultPhotoOriginalReaderTests: XCTestCase {
  @MainActor func testOriginalIsUnnamedBeforeFirstByteAndReaderClosesAfterUse() async throws {
    let root = try Self.temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    var borrowed: FileHandle?
    try await VaultPhotoOriginalReader.withSpool(maximumBytes: 3, temporaryRoot: root) { sink in
      try Self.requireEmpty(root)
      try await PhotoBackupResourceRequest.run(current: { true }, sink: sink) {
        @Sendable data, done in
        data(Data([1, 2]))
        data(Data([3]))
        done(true)
        return {}
      }
    } consume: { reader, length in
      try Self.requireEmpty(root)
      borrowed = reader
      XCTAssertEqual(length, 3)
      XCTAssertEqual(fcntl(reader.fileDescriptor, F_GETFL) & O_ACCMODE, O_RDONLY)
      XCTAssertEqual(try reader.offset(), 0)
      XCTAssertEqual(try reader.read(upToCount: 4), Data([1, 2, 3]))
    }
    XCTAssertNotNil(borrowed)
    XCTAssertThrowsError(try borrowed?.offset())
    try Self.requireEmpty(root)
  }

  @MainActor func testOverBudgetOriginalIsNeverExposed() async throws {
    let root = try Self.temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      try await VaultPhotoOriginalReader.withSpool(maximumBytes: 2, temporaryRoot: root) { sink in
        try await PhotoBackupResourceRequest.run(current: { true }, sink: sink) {
          @Sendable data, done in
          data(Data([1, 2]))
          data(Data([3]))
          done(true)
          return {}
        }
      } consume: { _, _ in
        XCTFail("Over-budget original reached the vault writer")
      }
      XCTFail("Over-budget original returned success")
    } catch {
      XCTAssertEqual(error as? UploadStagingError, .sizeLimit)
    }
    try Self.requireEmpty(root)
  }

  @MainActor func testProviderFailureAfterPartialBytesIsNeverExposed() async throws {
    let root = try Self.temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      try await VaultPhotoOriginalReader.withSpool(maximumBytes: 3, temporaryRoot: root) { sink in
        try await PhotoBackupResourceRequest.run(current: { true }, sink: sink) {
          @Sendable data, done in
          data(Data([1, 2]))
          done(false)
          return {}
        }
      } consume: { _, _ in
        XCTFail("Failed original reached the vault writer")
      }
      XCTFail("Failed original returned success")
    } catch {
      XCTAssertEqual(error as? PhotoBackupResourceReadError, .originalUnavailable)
    }
    try Self.requireEmpty(root)
  }

  @MainActor func testCancellationAfterPartialBytesLeavesNoOriginal() async throws {
    let root = try Self.temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let (started, signal) = AsyncStream<Void>.makeStream()
    let task = Task {
      try await VaultPhotoOriginalReader.withSpool(maximumBytes: 3, temporaryRoot: root) { sink in
        try await PhotoBackupResourceRequest.run(current: { true }, sink: sink) {
          @Sendable data, _ in
          data(Data([1, 2]))
          signal.yield(())
          signal.finish()
          return {}
        }
      } consume: { _, _ in
        XCTFail("Cancelled original reached the vault writer")
      }
    }
    for await _ in started { task.cancel() }
    do {
      try await task.value
      XCTFail("Cancelled original returned success")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    try Self.requireEmpty(root)
  }

  private static func temporaryRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  private static func requireEmpty(_ root: URL) throws {
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
  }
}
