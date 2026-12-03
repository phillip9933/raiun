import Darwin
import Foundation
import XCTest

@testable import RaiunCore

private struct PreviewByteTransport: FileDownloadTransport {
  func receive(
    _ request: URLRequest,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    try await validate(
      FileDownloadMetadata(
        url: request.url!, status: 200, headers: ["ETag": "\"v1\"", "Content-Length": "6"]))
    try await consume(Data("abcdef".utf8))
  }
}

final class PreviewFilesTests: XCTestCase {
  private let account = "A1111111-1111-4111-8111-111111111111"

  func testVerifiedDownloaderBytesBecomeOpaquePrivateLeaseWithoutOfflineOrMetadataInventory()
    async throws
  {
    let root = try workspace()
    let files = try PreviewFiles(root: root)
    let reserved = try files.reserve(
      accountID: account, name: "Remote Document.PDF", expectedLength: 6)
    XCTAssertEqual(reserved.accountID, account)
    XCTAssertEqual(reserved.destination.lastPathComponent, "content.pdf")
    XCTAssertEqual(
      reserved.destination.deletingLastPathComponent().lastPathComponent,
      reserved.id.uuidString.lowercased())
    XCTAssertFalse(FileManager.default.fileExists(atPath: reserved.destination.path))
    try await download(reserved)
    let ready = try files.finish(reserved)
    let url = try files.fileURL(for: ready)
    XCTAssertEqual(ready.id, reserved.id)
    XCTAssertEqual(ready.length, 6)
    XCTAssertEqual(try Data(contentsOf: url), Data("abcdef".utf8))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Previews"])
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path),
      ["content.pdf"])
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    XCTAssertEqual((attributes[.referenceCount] as? NSNumber)?.intValue, 1)
    XCTAssertEqual(
      (try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)[
        .posixPermissions] as? NSNumber)?.intValue, 0o700)
    XCTAssertEqual(
      try url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        .isExcludedFromBackup, true)
    #if os(iOS)
      // Simulator Foundation can omit this attribute; any reported class stays strict.
      #if targetEnvironment(simulator)
        if let value = attributes[.protectionKey] as? String {
          XCTAssertEqual(value, FileProtectionType.complete.rawValue)
        }
      #else
        XCTAssertEqual(
          try XCTUnwrap(attributes[.protectionKey] as? String), FileProtectionType.complete.rawValue
        )
      #endif
    #endif
    try files.discard(ready)
    try files.discard(ready)
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
  }

  func testUnsafeNamesAccountsAndSizeBoundsRefuseBeforeCreatingSession() throws {
    let root = try workspace()
    let files = try PreviewFiles(root: root)
    for length in [-1, PreviewFiles.maximumBytes + 1] {
      XCTAssertThrowsError(
        try files.reserve(accountID: account, name: "file.txt", expectedLength: length))
    }
    for name in [
      "", "../file", "x/y", "x%252fy", "Private.vault", String(repeating: "x", count: 4_097),
    ] {
      XCTAssertThrowsError(try files.reserve(accountID: account, name: name, expectedLength: 0))
    }
    XCTAssertThrowsError(
      try files.reserve(accountID: "../account", name: "file.txt", expectedLength: 0))
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    for name in ["no-extension", "file.\u{e9}", "file." + String(repeating: "x", count: 17)] {
      let reserved = try files.reserve(accountID: account, name: name, expectedLength: 0)
      XCTAssertEqual(reserved.destination.lastPathComponent, "content.data")
      try files.discard(reserved)
    }
  }

  func testWrongLengthOrAbsentFileCannotBecomeReady() throws {
    let root = try workspace()
    let files = try PreviewFiles(root: root)
    let reserved = try files.reserve(accountID: account, name: "file.txt", expectedLength: 6)
    XCTAssertThrowsError(try files.finish(reserved))
    try write(Data("short".utf8), to: reserved.destination)
    XCTAssertThrowsError(try files.finish(reserved))
    try files.discard(reserved)
  }

  func testActualOversizedSparsePayloadCannotBecomeReadyAndZeroLengthCan() throws {
    let root = try workspace()
    let files = try PreviewFiles(root: root)
    let reserved = try files.reserve(
      accountID: account, name: "large.txt", expectedLength: PreviewFiles.maximumBytes)
    let descriptor = Darwin.open(
      reserved.destination.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
    XCTAssertGreaterThanOrEqual(descriptor, 0)
    guard descriptor >= 0 else { return }
    XCTAssertEqual(Darwin.ftruncate(descriptor, off_t(PreviewFiles.maximumBytes + 1)), 0)
    XCTAssertEqual(Darwin.close(descriptor), 0)
    XCTAssertThrowsError(try files.finish(reserved))
    XCTAssertThrowsError(try files.discard(reserved))
    let empty = try files.reserve(accountID: account, name: "empty.txt", expectedLength: 0)
    try write(Data(), to: empty.destination)
    let ready = try files.finish(empty)
    XCTAssertEqual(try Data(contentsOf: files.fileURL(for: ready)).count, 0)
    try files.discard(ready)
  }

  func testReservationCleanupRefusesUnexpectedPayloadNameAndUnknownSessionEntry() throws {
    let root = try workspace()
    let files = try PreviewFiles(root: root)
    let reserved = try files.reserve(accountID: account, name: "file.txt", expectedLength: 6)
    let unexpected = reserved.destination.deletingLastPathComponent().appendingPathComponent(
      "content.pdf")
    try write(Data("abcdef".utf8), to: unexpected)
    XCTAssertThrowsError(try files.discard(reserved))
    XCTAssertTrue(FileManager.default.fileExists(atPath: unexpected.path))
    try FileManager.default.removeItem(at: unexpected)
    try files.discard(reserved)
    let accountURL = root.appendingPathComponent("Previews").appendingPathComponent(
      account.lowercased())
    try write(Data("external".utf8), to: accountURL.appendingPathComponent("unknown-file"))
    XCTAssertThrowsError(try files.cleanupOrphans(accountID: account))
    XCTAssertEqual(
      try Data(contentsOf: accountURL.appendingPathComponent("unknown-file")), Data("external".utf8)
    )
  }

  func testPreparedFileMutationRefusesAccessAndStrictCleanupWithoutDeletingIt() async throws {
    let root = try workspace()
    let files = try PreviewFiles(root: root)
    let reserved = try files.reserve(accountID: account, name: "file.txt", expectedLength: 6)
    try await download(reserved)
    let ready = try files.finish(reserved)
    let handle = try FileHandle(forWritingTo: reserved.destination)
    try handle.write(contentsOf: Data("ABCDEF".utf8))
    try handle.close()
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: reserved.destination.path)
    XCTAssertThrowsError(try files.fileURL(for: ready))
    XCTAssertThrowsError(try files.discard(ready))
    XCTAssertEqual(try Data(contentsOf: reserved.destination), Data("ABCDEF".utf8))
  }

  func testDifferentStoreOrReplacedSessionCannotUseOrDeleteOriginalLease() async throws {
    let root = try workspace()
    let otherRoot = try workspace()
    let files = try PreviewFiles(root: root)
    let reserved = try files.reserve(accountID: account, name: "file.txt", expectedLength: 6)
    try await download(reserved)
    let ready = try files.finish(reserved)
    XCTAssertThrowsError(try PreviewFiles(root: otherRoot).fileURL(for: ready))
    XCTAssertThrowsError(try PreviewFiles(root: otherRoot).discard(ready))
    let session = reserved.destination.deletingLastPathComponent()
    let original = root.appendingPathComponent("saved-original")
    try FileManager.default.moveItem(at: session, to: original)
    try FileManager.default.createDirectory(
      at: session, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    try write(Data("other!".utf8), to: reserved.destination)
    XCTAssertThrowsError(try files.fileURL(for: ready))
    XCTAssertThrowsError(try files.discard(reserved))
    XCTAssertEqual(try Data(contentsOf: reserved.destination), Data("other!".utf8))
    XCTAssertEqual(
      try Data(contentsOf: original.appendingPathComponent("content.txt")), Data("abcdef".utf8))
  }

  func testPayloadSymlinkHardlinkFifoAndUnknownLeafNeverTouchExternalSource() throws {
    for kind in 0..<4 {
      let root = try workspace()
      let files = try PreviewFiles(root: root)
      let reserved = try files.reserve(accountID: account, name: "file.txt", expectedLength: 6)
      let original = root.appendingPathComponent("external-source")
      try write(Data("abcdef".utf8), to: original)
      switch kind {
      case 0: XCTAssertEqual(Darwin.symlink(original.path, reserved.destination.path), 0)
      case 1: XCTAssertEqual(Darwin.link(original.path, reserved.destination.path), 0)
      case 2: XCTAssertEqual(Darwin.mkfifo(reserved.destination.path, mode_t(0o600)), 0)
      default:
        try write(Data("abcdef".utf8), to: reserved.destination)
        try write(
          Data("unknown".utf8),
          to: reserved.destination.deletingLastPathComponent().appendingPathComponent("removed"))
      }
      XCTAssertThrowsError(try files.finish(reserved))
      XCTAssertThrowsError(try files.discard(reserved))
      XCTAssertThrowsError(try files.cleanupOrphans(accountID: account))
      XCTAssertEqual(try Data(contentsOf: original), Data("abcdef".utf8))
    }
  }

  func testRootAccountAndSessionSymlinksNeverAuthorizeOutsideWrites() throws {
    let root = try workspace()
    let outside = try workspace()
    let alias = root.appendingPathComponent("alias", isDirectory: true)
    XCTAssertEqual(Darwin.symlink(outside.path, alias.path), 0)
    XCTAssertThrowsError(
      try PreviewFiles(root: alias).reserve(accountID: account, name: "file.txt", expectedLength: 0)
    )
    let files = try PreviewFiles(root: root)
    let empty = try files.reserve(accountID: account, name: "file.txt", expectedLength: 0)
    try files.discard(empty)
    let accountURL = root.appendingPathComponent("Previews").appendingPathComponent(
      account.lowercased())
    try FileManager.default.removeItem(at: accountURL)
    XCTAssertEqual(Darwin.symlink(outside.path, accountURL.path), 0)
    XCTAssertThrowsError(try files.reserve(accountID: account, name: "file.txt", expectedLength: 0))
    XCTAssertThrowsError(try files.cleanupOrphans(accountID: account))
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    let sessionRoot = try workspace()
    let sessionFiles = try PreviewFiles(root: sessionRoot)
    let reserved = try sessionFiles.reserve(accountID: account, name: "file.txt", expectedLength: 0)
    let session = reserved.destination.deletingLastPathComponent()
    try FileManager.default.removeItem(at: session)
    XCTAssertEqual(Darwin.symlink(outside.path, session.path), 0)
    XCTAssertThrowsError(try sessionFiles.finish(reserved))
    XCTAssertThrowsError(try sessionFiles.discard(reserved))
    XCTAssertThrowsError(try sessionFiles.cleanupOrphans(accountID: account))
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
  }

  func testStartupCleanupIsBatchedAndPreservesAnotherAccount() async throws {
    let root = try workspace()
    let files = try PreviewFiles(root: root)
    for _ in 0..<5 {
      _ = try files.reserve(accountID: account, name: "file.txt", expectedLength: 0)
    }
    let other = try files.reserve(
      accountID: UUID().uuidString, name: "other.txt", expectedLength: 6)
    try await download(other)
    let ready = try files.finish(other)
    let restarted = try PreviewFiles(root: root)
    XCTAssertEqual(
      try restarted.cleanupOrphans(accountID: account, maximumSessions: 2),
      PreviewCleanupResult(removed: 2, more: true))
    XCTAssertEqual(
      try restarted.cleanupOrphans(accountID: account, maximumSessions: 2),
      PreviewCleanupResult(removed: 2, more: true))
    XCTAssertEqual(
      try restarted.cleanupOrphans(accountID: account, maximumSessions: 2),
      PreviewCleanupResult(removed: 1, more: false))
    XCTAssertEqual(try Data(contentsOf: restarted.fileURL(for: ready)), Data("abcdef".utf8))
    XCTAssertThrowsError(try restarted.cleanupOrphans(accountID: account, maximumSessions: 0))
    XCTAssertThrowsError(try restarted.cleanupOrphans(accountID: account, maximumSessions: 129))
  }

  func testInterruptedDownloaderPublicationPairCleansOnlyItsTwoOwnedLinks() throws {
    let root = try workspace()
    let files = try PreviewFiles(root: root)
    let reserved = try files.reserve(accountID: account, name: "file.txt", expectedLength: 6)
    try write(Data("abcdef".utf8), to: reserved.destination)
    let partial = reserved.destination.deletingLastPathComponent().appendingPathComponent(
      ".raiun-download-\(UUID().uuidString).partial")
    XCTAssertEqual(Darwin.link(reserved.destination.path, partial.path), 0)
    XCTAssertThrowsError(try files.finish(reserved))
    XCTAssertEqual(
      try files.cleanupOrphans(accountID: account), PreviewCleanupResult(removed: 1, more: false))
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: reserved.destination.deletingLastPathComponent().path))
  }

  func testInterruptedPartialAndEmptySessionAreRemovedWithoutFollowingUnknownDirectories() throws {
    let root = try workspace()
    let files = try PreviewFiles(root: root)
    let reserved = try files.reserve(accountID: account, name: "file.txt", expectedLength: 6)
    let partial = reserved.destination.deletingLastPathComponent().appendingPathComponent(
      ".raiun-download-\(UUID().uuidString).partial")
    try write(Data("abc".utf8), to: partial)
    try files.discard(reserved)
    _ = try files.reserve(accountID: account, name: "empty.txt", expectedLength: 0)
    XCTAssertEqual(try files.cleanupOrphans(accountID: account).removed, 1)
    let blocked = try files.reserve(accountID: account, name: "file.txt", expectedLength: 0)
    try FileManager.default.createDirectory(
      at: blocked.destination, withIntermediateDirectories: false)
    XCTAssertThrowsError(try files.discard(blocked))
    XCTAssertTrue(FileManager.default.fileExists(atPath: blocked.destination.path))
  }

  func testPermanentRemovalMarkerBlocksLateWorkAfterFailedCleanupAndRestart() async throws {
    let root = try workspace()
    let files = try PreviewFiles(root: root)
    let reserved = try files.reserve(accountID: account, name: "file.txt", expectedLength: 6)
    try await download(reserved)
    let ready = try files.finish(reserved)
    let obstruction = reserved.destination.deletingLastPathComponent().appendingPathComponent(
      "unknown")
    try write(Data("obstruction".utf8), to: obstruction)
    // Caller has already persisted journal intent and drained viewers/downloads.
    XCTAssertThrowsError(try files.removeAccount(accountID: account))
    let restarted = try PreviewFiles(root: root)
    XCTAssertThrowsError(
      try restarted.reserve(accountID: account, name: "late.txt", expectedLength: 6)
    ) {
      XCTAssertEqual($0 as? PreviewFilesError, .accountRemoved)
    }
    XCTAssertThrowsError(try restarted.finish(reserved)) {
      XCTAssertEqual($0 as? PreviewFilesError, .accountRemoved)
    }
    XCTAssertThrowsError(try restarted.fileURL(for: ready))
    try FileManager.default.removeItem(at: obstruction)
    XCTAssertEqual(try restarted.removeAccount(accountID: account).removed, 1)
    XCTAssertEqual(try restarted.removeAccount(accountID: account).removed, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: reserved.destination.path))
  }

  func testPreCancelledReservationMakesNoDirectory() async throws {
    let root = try workspace()
    let files = try PreviewFiles(root: root)
    let owner = account
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try files.reserve(accountID: owner, name: "cancelled.txt", expectedLength: 0)
    }
    do {
      _ = try await task.value
      XCTFail("Cancelled preview allocated storage")
    } catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  private func download(_ reservation: PreviewReservation) async throws {
    var request = URLRequest(
      url: URL(string: "https://cloud.example.test/dav/spaces/storage/file")!)
    request.httpMethod = "GET"
    request.setValue("\"v1\"", forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    _ = try await FileDownloader(transport: PreviewByteTransport()).download(
      request: request, expectedETag: "\"v1\"", expectedLength: 6,
      destination: reservation.destination)
  }

  private func write(_ data: Data, to url: URL) throws {
    XCTAssertTrue(
      FileManager.default.createFile(
        atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]))
  }
  private func workspace() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "preview-files-\(UUID().uuidString)", isDirectory: true
    ).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root
  }
}
