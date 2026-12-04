import Darwin
import Foundation
import Synchronization
import XCTest

@testable import RaiunCore

private actor ImportProgress {
  private var values: [Int64] = []
  func append(_ value: Int64) { values.append(value) }
  func snapshot() -> [Int64] { values }
}

private actor CapturedStreamSink {
  private var sink: (@Sendable (Data) throws -> Void)?
  func retain(_ append: @escaping @Sendable (Data) throws -> Void) { sink = append }
  func sendLater() throws {
    let append = try XCTUnwrap(sink)
    try append(Data([99]))
  }
}

private final class StagingAdmission: Sendable {
  let admitted = Mutex(true)
}

final class UploadStagingTests: XCTestCase {
  private let account = "11111111-1111-4111-8111-111111111111"
  private let otherAccount = "22222222-2222-4222-8222-222222222222"

  func testStreamPublishesMeasuredLengthAndRejectsCallbacksAfterCommit() async throws {
    let root = try workspace().appendingPathComponent("Uploads")
    let staging = try UploadStaging(root: root)
    let first = Data(repeating: 1, count: 130_000)
    let second = Data([2, 3, 4])
    let callbacks = CapturedStreamSink()
    let file = try await staging.importStream(accountID: account, maximumBytes: 140_000) { emit in
      try emit(first)
      await callbacks.retain(emit)
      try emit(second)
    }
    XCTAssertEqual(file.length, Int64(first.count + second.count))
    XCTAssertEqual(try Data(contentsOf: file.url), first + second)
    do {
      try await callbacks.sendLater()
      XCTFail("A stale callback wrote into a committed file")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    XCTAssertEqual(try Data(contentsOf: file.url), first + second)
  }

  func testStreamBudgetFailureCannotPublishEvenIfTheProducerIgnoresIt() async throws {
    let root = try workspace().appendingPathComponent("Uploads")
    let staging = try UploadStaging(root: root)
    do {
      _ = try await staging.importStream(accountID: account, maximumBytes: 70_000) { emit in
        try? emit(Data(repeating: 1, count: 80_000))
      }
      XCTFail("An over-budget stream published a partial file")
    } catch {
      XCTAssertEqual(error as? UploadStagingError, .sizeLimit)
    }
    XCTAssertTrue(try entries(in: root.appendingPathComponent(account)).isEmpty)
  }

  func testCancelledStageRetriesOnlyItsOwnedNamesInTheOriginalDirectory() async throws {
    let parent = try workspace()
    let root = parent.appendingPathComponent("Uploads")
    let directory = root.appendingPathComponent(account)
    let staging = try UploadStaging(root: root)
    let accountID = account
    let sentinel = Data([99])
    defer { _ = Darwin.chmod(directory.path, mode_t(0o700)) }
    let operation = Task {
      try await staging.importStream(accountID: accountID, maximumBytes: 1) { emit in
        try emit(Data([1]))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let partial = try XCTUnwrap(names.first { $0.hasSuffix(".partial") })
        let stem = String(partial.dropFirst().dropLast(".partial".count))
        try sentinel.write(to: directory.appendingPathComponent(stem + ".upload"))
        let result = Darwin.chmod(directory.path, mode_t(0o500))
        guard result == 0 else { throw UploadStagingError.localStorage }
        withUnsafeCurrentTask { $0?.cancel() }
        try Task.checkCancellation()
      }
    }
    let receipt: UploadStagingCleanupReceipt
    do {
      _ = try await operation.value
      XCTFail("Cancelled input was published")
      return
    } catch let pending as UploadStagingCleanupReceipt {
      receipt = pending
    }
    XCTAssertEqual(receipt.accountID, account)
    XCTAssertFalse(receipt.published)
    XCTAssertTrue(receipt.wasCancelled)
    let stem = receipt.id.uuidString.lowercased()
    let partial = "." + stem + ".partial"
    let final = stem + ".upload"
    XCTAssertEqual(try entries(in: directory), [partial, final])
    XCTAssertThrowsError(try staging.retryCleanup(receipt)) {
      XCTAssertEqual($0 as? UploadStagingError, .cleanupFailed)
    }
    let otherRoot = parent.appendingPathComponent("Other")
    let other = try UploadStaging(root: otherRoot)
    XCTAssertThrowsError(try other.retryCleanup(receipt)) {
      XCTAssertEqual($0 as? UploadStagingError, .invalidPath)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: otherRoot.path))
    XCTAssertEqual(Darwin.chmod(directory.path, mode_t(0o700)), 0)
    try staging.retryCleanup(receipt)
    try staging.retryCleanup(receipt)
    XCTAssertEqual(try entries(in: directory), [final])
    XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(final)), sentinel)
  }

  func testImportsBoundedChunksIntoOpaqueProtectedAccountFileWithoutChangingOriginal() async throws
  {
    let parent = try workspace()
    let original = parent.appendingPathComponent("private-source-name.txt")
    let content = Data(repeating: 0x61, count: 150_000)
    try content.write(to: original)
    let staging = try UploadStaging(root: parent.appendingPathComponent("Uploads"))
    let progress = ImportProgress()
    let imported = try await staging.importFile(
      from: original, accountID: account, maximumBytes: 150_000,
      progress: { copied, total in
        XCTAssertEqual(total, 150_000)
        await progress.append(copied)
      })
    XCTAssertEqual(imported.length, 150_000)
    XCTAssertEqual(imported.accountID, account)
    XCTAssertEqual(imported.url.lastPathComponent, imported.id.uuidString.lowercased() + ".upload")
    XCTAssertEqual(imported.url.deletingLastPathComponent().lastPathComponent, account)
    XCTAssertEqual(try Data(contentsOf: imported.url), content)
    XCTAssertEqual(try Data(contentsOf: original), content)
    let values = await progress.snapshot()
    XCTAssertEqual(values, [65_536, 131_072, 150_000])
    let attributes = try FileManager.default.attributesOfItem(atPath: imported.url.path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    XCTAssertEqual((attributes[.referenceCount] as? NSNumber)?.intValue, 1)
    #if os(iOS)
      // FileManager returns an NSString, rather than the Swift protection wrapper.
      let value = try XCTUnwrap(attributes[.protectionKey], "Missing file protection attribute")
      let protection = try XCTUnwrap(
        value as? String, "Expected NSString protection, got \(type(of: value))")
      XCTAssertEqual(protection, FileProtectionType.complete.rawValue)
    #endif
    let root = imported.url.deletingLastPathComponent().deletingLastPathComponent()
    XCTAssertEqual(
      try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    XCTAssertEqual(
      try entries(in: imported.url.deletingLastPathComponent()), [imported.url.lastPathComponent])
  }

  func testEmptyFileAndRepeatedImportsUseIndependentOpaqueFiles() async throws {
    let parent = try workspace()
    let source = parent.appendingPathComponent("empty")
    try Data().write(to: source)
    let staging = try UploadStaging(root: parent.appendingPathComponent("Uploads"))
    let first = try await staging.importFile(from: source, accountID: account, maximumBytes: 0)
    let second = try await staging.importFile(from: source, accountID: account, maximumBytes: 0)
    XCTAssertNotEqual(first.id, second.id)
    XCTAssertEqual(first.length, 0)
    XCTAssertEqual(try Data(contentsOf: first.url), Data())
    try staging.discard(first)
    try staging.discard(first)
    XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
  }

  func testInMemoryImportPreservesBytesAndSharesProtectedCleanup() async throws {
    let parent = try workspace()
    let root = parent.appendingPathComponent("Uploads")
    let staging = try UploadStaging(root: root)
    let content = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0) })
    let progress = ImportProgress()
    let file = try await staging.importData(content, accountID: account, maximumBytes: 150_000) {
      copied, total in
      XCTAssertEqual(total, 150_000)
      await progress.append(copied)
    }
    let values = await progress.snapshot()
    XCTAssertEqual(values, [65_536, 131_072, 150_000])
    XCTAssertEqual(file.length, 150_000)
    XCTAssertEqual(try Data(contentsOf: file.url), content)
    XCTAssertEqual(try entries(in: parent), ["Uploads"])
    let attributes = try FileManager.default.attributesOfItem(atPath: file.url.path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    #if os(iOS)
      XCTAssertEqual(attributes[.protectionKey] as? String, FileProtectionType.complete.rawValue)
    #endif
    try staging.discard(file)
    XCTAssertTrue(try entries(in: root.appendingPathComponent(account)).isEmpty)
  }

  func testInMemoryImportRejectsLimitAndCancellationWithoutPublishing() async throws {
    let parent = try workspace()
    let root = parent.appendingPathComponent("Uploads")
    let staging = try UploadStaging(root: root)
    let content = Data(repeating: 0xbc, count: 100_000)
    do {
      _ = try await staging.importData(content, accountID: account, maximumBytes: 99_999)
      XCTFail("Oversized input was admitted")
    } catch { XCTAssertEqual(error as? UploadStagingError, .sizeLimit) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    let accountID = account
    let operation = Task {
      try await staging.importData(
        content, accountID: accountID, maximumBytes: 100_000,
        progress: { _, _ in withUnsafeCurrentTask { $0?.cancel() } })
    }
    do {
      _ = try await operation.value
      XCTFail("Cancelled input was published")
    } catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertTrue(try entries(in: root.appendingPathComponent(account)).isEmpty)
  }

  func testInMemoryAdmissionRevocationStopsAfterFirstChunkAndKeepsOtherStage() async throws {
    let root = try workspace().appendingPathComponent("Uploads")
    let staging = try UploadStaging(root: root)
    let prior = try await staging.importData(Data([5]), accountID: account, maximumBytes: 1)
    let bytes = Data(repeating: 42, count: 150_000)
    let admission = StagingAdmission()
    let progress = ImportProgress()
    do {
      _ = try await staging.importData(
        bytes, accountID: account, maximumBytes: 150_000,
        checkAdmission: {
          guard admission.admitted.withLock({ $0 }) else { throw CancellationError() }
        },
        progress: { copied, _ in
          admission.admitted.withLock { $0 = false }
          await progress.append(copied)
        })
      XCTFail("Revoked memory source was staged")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    let copied = await progress.snapshot()
    XCTAssertEqual(copied, [65_536])
    XCTAssertEqual(
      try entries(in: prior.url.deletingLastPathComponent()), [prior.url.lastPathComponent])
    XCTAssertEqual(try Data(contentsOf: prior.url), Data([5]))
  }

  func testInvalidAccountsRootAndExceededSizeBudgetNeverAdmitFile() async throws {
    let parent = try workspace()
    let source = parent.appendingPathComponent("source")
    try Data("data".utf8).write(to: source)
    let root = parent.appendingPathComponent("Uploads")
    let staging = try UploadStaging(root: root)
    for accountID in ["../outside", "", "not-an-account"] {
      do {
        _ = try await staging.importFile(from: source, accountID: accountID, maximumBytes: 4)
        XCTFail("Invalid account accepted")
      } catch { XCTAssertEqual(error as? UploadStagingError, .invalidPath) }
    }
    for limit in [Int64(-1), 3] {
      do {
        _ = try await staging.importFile(from: source, accountID: account, maximumBytes: limit)
        XCTFail("Oversized import admitted")
      } catch { XCTAssertEqual(error as? UploadStagingError, .sizeLimit) }
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    XCTAssertThrowsError(try UploadStaging(root: URL(fileURLWithPath: "/")))
    XCTAssertThrowsError(try UploadStaging(root: URL(string: "https://outside.example.test")!))
    XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
  }

  func testSymlinkHardlinkDirectoryAndFifoSourcesAreRejected() async throws {
    let parent = try workspace()
    let source = parent.appendingPathComponent("source")
    try Data("data".utf8).write(to: source)
    let symlink = parent.appendingPathComponent("symlink")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: source)
    let fifo = parent.appendingPathComponent("fifo")
    XCTAssertEqual(Darwin.mkfifo(fifo.path, 0o600), 0)
    let hardlink = parent.appendingPathComponent("hardlink")
    try FileManager.default.linkItem(at: source, to: hardlink)
    let staging = try UploadStaging(root: parent.appendingPathComponent("Uploads"))
    for input in [symlink, source, hardlink, parent, fifo] {
      do {
        _ = try await staging.importFile(from: input, accountID: account, maximumBytes: 4)
        XCTFail("Nonprivate regular source admitted")
      } catch { XCTAssertEqual(error as? UploadStagingError, .invalidSource) }
    }
    XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
  }

  func testCancellationAfterFirstChunkRemovesPartialAndPreservesSource() async throws {
    let parent = try workspace()
    let source = parent.appendingPathComponent("source")
    let data = Data(repeating: 0x42, count: 100_000)
    try data.write(to: source)
    let root = parent.appendingPathComponent("Uploads")
    let staging = try UploadStaging(root: root)
    let accountID = account
    let operation = Task {
      try await staging.importFile(
        from: source, accountID: accountID, maximumBytes: 100_000,
        progress: { _, _ in withUnsafeCurrentTask { $0?.cancel() } })
    }
    do {
      _ = try await operation.value
      XCTFail("Cancelled import admitted")
    } catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertTrue(try entries(in: root.appendingPathComponent(account)).isEmpty)
    XCTAssertEqual(try Data(contentsOf: source), data)
  }

  func testSourceReplacementDuringImportCannotBecomeAnAdmittedUpload() async throws {
    let parent = try workspace()
    let source = parent.appendingPathComponent("source")
    let content = Data(repeating: 0x61, count: 100_000)
    try content.write(to: source)
    let root = parent.appendingPathComponent("Uploads")
    let staging = try UploadStaging(root: root)
    do {
      _ = try await staging.importFile(
        from: source, accountID: account, maximumBytes: 100_000,
        progress: { copied, _ in
          if copied == 65_536 {
            do { try Data("new".utf8).write(to: source, options: .atomic) } catch {
              XCTFail("Could not replace the synthetic source")
            }
          }
        })
      XCTFail("Changed source admitted")
    } catch { XCTAssertTrue(error is UploadStagingError) }
    XCTAssertTrue(try entries(in: root.appendingPathComponent(account)).isEmpty)
    XCTAssertEqual(try Data(contentsOf: source), Data("new".utf8))
  }

  func testStartupCleanupRetainsJournaledFilesAndRemovesInterruptedAndOrphanedFiles() async throws {
    let parent = try workspace()
    let source = parent.appendingPathComponent("source")
    try Data("data".utf8).write(to: source)
    let root = parent.appendingPathComponent("Uploads")
    let staging = try UploadStaging(root: root)
    let retained = try await staging.importFile(from: source, accountID: account, maximumBytes: 4)
    let orphan = try await staging.importFile(from: source, accountID: account, maximumBytes: 4)
    let other = try await staging.importFile(from: source, accountID: otherAccount, maximumBytes: 4)
    let partial = root.appendingPathComponent(account)
      .appendingPathComponent("." + UUID().uuidString.lowercased() + ".partial")
    try Data("interrupted".utf8).write(to: partial)
    let reopened = try UploadStaging(root: root)
    let result = try reopened.cleanupOrphans(accountID: account, retaining: [retained.id])
    XCTAssertEqual(result.removed, 2)
    XCTAssertFalse(result.more)
    XCTAssertTrue(FileManager.default.fileExists(atPath: retained.url.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.url.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
    XCTAssertEqual(try Data(contentsOf: other.url), Data("data".utf8))
    _ = try reopened.cleanupOrphans(accountID: account)
    XCTAssertFalse(FileManager.default.fileExists(atPath: retained.url.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: other.url.path))
  }

  func testCleanupIsBoundedAndDoesNotFollowOwnedSymlinkLeaves() async throws {
    let parent = try workspace()
    let source = parent.appendingPathComponent("outside")
    try Data("preserve".utf8).write(to: source)
    let root = parent.appendingPathComponent("Uploads")
    let staging = try UploadStaging(root: root)
    _ = try staging.cleanupOrphans(accountID: account)
    let directory = root.appendingPathComponent(account)
    for _ in 0..<128 {
      try Data().write(
        to: directory.appendingPathComponent(UUID().uuidString.lowercased() + ".upload"))
    }
    try FileManager.default.createSymbolicLink(
      at: directory.appendingPathComponent(UUID().uuidString.lowercased() + ".upload"),
      withDestinationURL: source)
    let first = try staging.cleanupOrphans(accountID: account)
    XCTAssertEqual(first.removed, 128)
    XCTAssertTrue(first.more)
    XCTAssertEqual(try entries(in: directory).count, 1)
    let last = try staging.cleanupOrphans(accountID: account)
    XCTAssertEqual(last.removed, 1)
    XCTAssertFalse(last.more)
    XCTAssertEqual(try Data(contentsOf: source), Data("preserve".utf8))
  }

  func testCleanupRejectsUnknownAndDirectoryEntriesWithoutTraversingThem() throws {
    for name in ["unrelated.txt", UUID().uuidString.lowercased() + ".upload"] {
      let parent = try workspace()
      let root = parent.appendingPathComponent("Uploads")
      let staging = try UploadStaging(root: root)
      _ = try staging.cleanupOrphans(accountID: account)
      let entry = root.appendingPathComponent(account).appendingPathComponent(name)
      try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: false)
      try Data("preserve".utf8).write(to: entry.appendingPathComponent("child"))
      XCTAssertThrowsError(try staging.cleanupOrphans(accountID: account))
      XCTAssertEqual(
        try Data(contentsOf: entry.appendingPathComponent("child")), Data("preserve".utf8))
    }
  }

  func testRootAccountAliasesAndCrossRootDiscardCannotEscapePrivateBoundary() async throws {
    let parent = try workspace()
    let source = parent.appendingPathComponent("source")
    try Data("data".utf8).write(to: source)
    let first = try UploadStaging(root: parent.appendingPathComponent("first"))
    let imported = try await first.importFile(from: source, accountID: account, maximumBytes: 4)
    let secondRoot = parent.appendingPathComponent("second")
    let second = try UploadStaging(root: secondRoot)
    XCTAssertThrowsError(try second.discard(imported))
    try FileManager.default.createSymbolicLink(
      at: secondRoot.appendingPathComponent(otherAccount),
      withDestinationURL: imported.url.deletingLastPathComponent())
    XCTAssertThrowsError(try second.cleanupOrphans(accountID: otherAccount))
    let alias = parent.appendingPathComponent("root-alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: secondRoot)
    XCTAssertThrowsError(try UploadStaging(root: alias).cleanupOrphans(accountID: account))
    XCTAssertEqual(try Data(contentsOf: imported.url), Data("data".utf8))
  }

  private func workspace() throws -> URL {
    let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: parent) }
    return parent
  }

  private func entries(in directory: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
  }
}
