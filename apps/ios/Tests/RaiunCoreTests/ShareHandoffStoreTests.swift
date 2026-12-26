import Darwin
import Foundation
import XCTest

@testable import RaiunCore

final class ShareHandoffStoreTests: XCTestCase {
  func testDisplayNameRefusesPathsAndBidirectionalOverrides() {
    XCTAssertEqual(ShareHandoffStore.displayName("été.pdf"), "été.pdf")
    for invalid in [
      "", "..", "../personal.pdf", "folder\\private", "a\nb.pdf", "safe\u{202e}exe.pdf", "a%2fb",
    ] {
      XCTAssertNil(ShareHandoffStore.displayName(invalid))
    }
    XCTAssertNil(ShareHandoffStore.displayName(nil))
  }

  func testReviewSkipsDamagedOversizedAndForeignLeavesWithoutClaimingAny() async throws {
    let (base, root, store) = try workspace()
    let source = base.appendingPathComponent("source")
    let bytes = Data("synthetic".utf8)
    try bytes.write(to: source)
    let good = try store.publish(source: source, filename: "one.pdf")
    let other = try store.publish(source: source, filename: "two.pdf")
    func envelope(_ id: UUID) -> URL {
      root.appendingPathComponent(id.uuidString.lowercased() + ".ready")
    }
    let damaged = envelope(try store.publish(source: source, filename: "bad.pdf"))
    let oversized = envelope(try store.publish(source: source, filename: "large.pdf"))
    let size = UInt64(ShareHandoffStore.maximumPayloadBytes + 2_061)
    for (url, count) in [(damaged, UInt64(3)), (oversized, size)] {
      let handle = try FileHandle(forWritingTo: url)
      try handle.truncate(atOffset: count)
      try handle.close()
    }
    let alias = envelope(UUID())
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
    for name in ["invalid.ready", "unrelated.claimed", ".unrelated.partial"] {
      try bytes.write(to: root.appendingPathComponent(name))
    }
    let before = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
    let otherBytes = try Data(contentsOf: envelope(other))
    let page = try await store.pendingReader().next()
    XCTAssertEqual(Set(page.items.map(\.id)), [good, other])
    XCTAssertEqual(page.skipped, 4)
    XCTAssertFalse(page.hasMore)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), before)
    XCTAssertThrowsError(try store.pending())
    _ = try store.consume(good) { _, data in XCTAssertEqual(data, bytes) }
    XCTAssertEqual(try Data(contentsOf: envelope(other)), otherBytes)
    XCTAssertEqual(try Data(contentsOf: damaged), Data("Rai".utf8))
    XCTAssertEqual(try oversized.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int(size))
    XCTAssertEqual(try Data(contentsOf: source), bytes)
    XCTAssertEqual(
      try FileManager.default.destinationOfSymbolicLink(atPath: alias.path), source.path)
    for name in ["invalid.ready", "unrelated.claimed", ".unrelated.partial"] {
      XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), bytes)
    }
  }

  func testReviewAndExplicitImportPreserveOtherAccountStageAndUnselectedFiles() async throws {
    let (base, root, store) = try workspace()
    let staging = try UploadStaging(root: base.appendingPathComponent("Uploads", isDirectory: true))
    let otherBytes = Data("other account".utf8)
    let other = try await staging.importData(
      otherBytes, accountID: UUID().uuidString, maximumBytes: 128)
    defer { try? staging.discard(other) }
    let source = base.appendingPathComponent("shared.pdf")
    let bytes = Data("chosen".utf8)
    try bytes.write(to: source)
    let chosen = try store.publish(source: source, filename: "Shared.pdf")
    let unselected = try store.publish(source: source, filename: "Later.pdf")
    let unknown = root.appendingPathComponent("unknown.ready")
    try otherBytes.write(to: unknown)

    let page = try await store.pendingReader().next()
    XCTAssertEqual(page.skipped, 1)
    let item = try XCTUnwrap(page.items.first { $0.id == chosen })
    let account = UUID().uuidString
    let imported = try await staging.importIncomingShare(item, from: store, accountID: account)
    defer { try? staging.discard(imported) }
    XCTAssertEqual(imported.accountID, account.lowercased())
    XCTAssertEqual(imported.url.deletingLastPathComponent().lastPathComponent, account.lowercased())
    XCTAssertNotEqual(imported.accountID, other.accountID)
    XCTAssertEqual(try Data(contentsOf: imported.url), bytes)
    XCTAssertEqual(try Data(contentsOf: other.url), otherBytes)
    XCTAssertEqual(try Data(contentsOf: unknown), otherBytes)
    let remaining = try await store.pendingReader().next()
    XCTAssertEqual(remaining.items.map(\.id), [unselected])
    XCTAssertEqual(remaining.skipped, 1)
  }

  func testBoundedReviewReachesEveryItemAcrossPagesAndNeverRestartsAtEOF() async throws {
    let (base, root, store) = try workspace()
    let source = base.appendingPathComponent("source")
    try Data().write(to: source)
    var ids = Set<UUID>()
    for i in 0..<128 { ids.insert(try store.publish(source: source, filename: "file-\(i).txt")) }
    let exact = try await store.pendingReader().next()
    XCTAssertEqual(exact.items.count, 128)
    XCTAssertFalse(exact.hasMore)
    XCTAssertEqual(try store.pending().count, 128)
    ids.insert(try store.publish(source: source, filename: "last.txt"))
    XCTAssertThrowsError(try store.pending()) {
      XCTAssertEqual($0 as? ShareHandoffError, .sizeLimit)
    }
    let reader = store.pendingReader()
    let first = try await reader.next()
    XCTAssertEqual(first.items.count, 128)
    XCTAssertTrue(first.hasMore)
    let last = try await reader.next()
    XCTAssertEqual(last.items.count, 1)
    XCTAssertFalse(last.hasMore)
    XCTAssertEqual(Set((first.items + last.items).map(\.id)), ids)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 129)
    do {
      _ = try await reader.next()
      XCTFail("Exhausted reader restarted")
    } catch { XCTAssertEqual(error as? ShareHandoffError, .unavailable) }
  }

  func testPageLimitCountsInvalidNamesAndRechecksRootBeforeContinuing() async throws {
    let (base, root, store) = try workspace()
    for i in 0..<129 {
      try Data().write(to: root.appendingPathComponent("bad-\(i).ready"))
    }
    let reader = store.pendingReader()
    let first = try await reader.next()
    XCTAssertTrue(first.items.isEmpty)
    XCTAssertEqual(first.skipped, 128)
    XCTAssertTrue(first.hasMore)
    try FileManager.default.moveItem(at: root, to: base.appendingPathComponent("original"))
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    do {
      _ = try await reader.next()
      XCTFail("Admitted a replaced root")
    } catch { XCTAssertEqual(error as? ShareHandoffError, .invalidRoot) }
  }

  func testCancelledReviewLeavesReadyEnvelopeUntouched() async throws {
    let (base, _, store) = try workspace()
    let source = base.appendingPathComponent("source")
    try Data().write(to: source)
    let id = try store.publish(source: source, filename: "synthetic.txt")
    let reader = store.pendingReader()
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await reader.next()
    }
    do {
      _ = try await cancelled.value
      XCTFail("Cancelled review returned a page")
    } catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertEqual(try store.pending().map(\.id), [id])
  }

  func testProviderSuffixRequiresAgreementAndNeverRepairsAnUnsafeName() throws {
    func resolve(_ name: String?, _ file: String, matches: Bool = true) throws -> String {
      try ShareHandoffStore.providerFilename(
        suggestedName: name, representation: URL(fileURLWithPath: "/private/" + file),
        typeMatchesExtension: matches)
    }
    XCTAssertEqual(try resolve("写真", "tmp.JPG"), "写真.JPG")
    XCTAssertEqual(try resolve("Receipt", "tmp.pdf"), "Receipt.pdf")
    XCTAssertEqual(try resolve("Movie", "tmp.mp4"), "Movie.mp4")
    XCTAssertEqual(try resolve("Audio", "tmp.m4a"), "Audio.m4a")
    XCTAssertEqual(try resolve("Original.txt", "tmp.pdf"), "Original.txt")
    XCTAssertEqual(try resolve("Original", "tmp.jpg", matches: false), "Original")
    XCTAssertEqual(try resolve(nil, "file.png"), "file.png")
    XCTAssertEqual(try resolve(".hidden", "tmp.png"), ".hidden")
    let limit = String(repeating: "a", count: 255)
    XCTAssertEqual(try resolve(limit, "tmp.jpg"), limit)
    for suffix in ["tmp", "vault", "sh", "exe", "unknown", ""] {
      XCTAssertEqual(try resolve("report", "tmp." + suffix), "report")
    }
    for invalid in ["", "..", "a/b", "bad\\name", "a\n", "%252f", "private.vault", limit + "a"] {
      XCTAssertThrowsError(try resolve(invalid, "tmp.jpg"))
    }
  }

  func testSynchronousPublicationSurvivesCallbackSourceRemovalAndConsumesExactlyOnce() throws {
    let (base, root, store) = try workspace()
    let source = base.appendingPathComponent("provider-copy")
    let original = Data(repeating: 0x61, count: 150_000)
    try original.write(to: source)
    let id = try store.publish(source: source, filename: "研究 [draft].txt")
    let pending = try store.pending()
    XCTAssertEqual(pending.map(\.id), [id])
    XCTAssertEqual(pending.first?.filename, "研究 [draft].txt")
    XCTAssertEqual(pending.first?.length, 150_000)
    XCTAssertEqual(try Data(contentsOf: source), original)
    try FileManager.default.removeItem(at: source)  // Simulate callback return.
    let ready = root.appendingPathComponent(id.uuidString.lowercased() + ".ready")
    let attributes = try FileManager.default.attributesOfItem(atPath: ready.path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    #if os(iOS)
      XCTAssertEqual(attributes[.protectionKey] as? String, FileProtectionType.complete.rawValue)
    #endif
    var received = Data()
    var sizes: [Int] = []
    let metadata = try store.consume(id) { metadata, chunk in
      XCTAssertEqual(metadata.filename, "研究 [draft].txt")
      sizes.append(chunk.count)
      received.append(chunk)
    }
    XCTAssertEqual(metadata.length, 150_000)
    XCTAssertEqual(received, original)
    XCTAssertEqual(sizes, [65_536, 65_536, 18_928])
    XCTAssertThrowsError(try store.consume(id) { _, _ in XCTFail("Repeated claim") })
    XCTAssertTrue(try store.pending().isEmpty)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  func testEmptyFileDeliversOneEmptyChunkAndPreservesLiteralUnicodeName() throws {
    let (base, _, store) = try workspace()
    let source = base.appendingPathComponent("empty")
    try Data().write(to: source)
    let name = "cafe\u{0301}.txt"
    let id = try store.publish(source: source, filename: name)
    var calls = 0
    _ = try store.consume(id) { metadata, data in
      calls += 1
      XCTAssertEqual(Data(metadata.filename.utf8), Data(name.utf8))
      XCTAssertEqual(metadata.length, 0)
      XCTAssertTrue(data.isEmpty)
    }
    XCTAssertEqual(calls, 1)
  }

  func testPrivateUploadStageConsumesOnlyTheReviewedHandoffAfterCommit() async throws {
    let (base, root, store) = try workspace()
    let source = base.appendingPathComponent("provider-copy")
    let bytes = Data(repeating: 0xC2, count: 80_000)
    try bytes.write(to: source)
    let id = try store.publish(source: source, filename: "shared.txt")
    let metadata = try XCTUnwrap(store.pending().first)
    XCTAssertEqual(metadata.id, id)
    let staging = try UploadStaging(root: base.appendingPathComponent("Uploads", isDirectory: true))
    let saved = try await staging.importIncomingShare(
      metadata, from: store, accountID: UUID().uuidString)
    defer { try? staging.discard(saved) }
    XCTAssertEqual(try Data(contentsOf: saved.url), bytes)
    XCTAssertEqual(try Data(contentsOf: source), bytes)
    XCTAssertTrue(try store.pending().isEmpty)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  func testCancellationBeforePublicationRollsBackOwnedPartialWithoutChangingSource() throws {
    let (base, root, store) = try workspace()
    let source = base.appendingPathComponent("original")
    let original = Data(repeating: 7, count: 100_000)
    try original.write(to: source)
    var checks = 0
    XCTAssertThrowsError(
      try store.publish(source: source, filename: "File.txt") {
        checks += 1
        if checks == 3 { throw CancellationError() }
      }
    ) { XCTAssertTrue($0 is CancellationError) }
    XCTAssertEqual(try Data(contentsOf: source), original)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  func testCancelledOrFailedConsumerNeverRequeuesOrPermitsAnotherClaim() throws {
    for cancellation in [false, true] {
      let (base, root, store) = try workspace()
      let source = base.appendingPathComponent("source")
      try Data(repeating: 1, count: 100_000).write(to: source)
      let id = try store.publish(source: source, filename: "File.txt")
      var checks = 0
      var deliveries = 0
      XCTAssertThrowsError(
        try store.consume(
          id,
          checkCancellation: {
            checks += 1
            if cancellation && checks == 3 { throw CancellationError() }
          }
        ) { _, _ in
          deliveries += 1
          throw SyntheticFailure.stop
        })
      XCTAssertEqual(deliveries, cancellation ? 0 : 1)
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: root.appendingPathComponent(
            id.uuidString.lowercased() + ".ready"
          ).path))
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: root.appendingPathComponent(
            id.uuidString.lowercased() + ".claimed"
          ).path))
      XCTAssertThrowsError(try store.consume(id) { _, _ in XCTFail("Quarantined claim replayed") })
    }
  }

  func testUnsafeNamesSymlinkDirectoryAndHardlinkedSourcesRefuseWithoutPublication() throws {
    let (base, root, store) = try workspace()
    let source = base.appendingPathComponent("source")
    try Data("private".utf8).write(to: source)
    for name in [
      "", ".", "..", "a/b", "a\\b", "a\n", "Secret.vault", "%2f",
      String(repeating: "a", count: 256),
    ] {
      XCTAssertThrowsError(try store.publish(source: source, filename: name))
    }
    let alias = base.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
    XCTAssertThrowsError(try store.publish(source: alias, filename: "File.txt"))
    XCTAssertThrowsError(try store.publish(source: base, filename: "File.txt"))
    let hardlink = base.appendingPathComponent("hardlink")
    try FileManager.default.linkItem(at: source, to: hardlink)
    XCTAssertThrowsError(try store.publish(source: source, filename: "File.txt"))
    XCTAssertEqual(try Data(contentsOf: source), Data("private".utf8))
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  func testSymlinkRootAndReplacementRootAreRefused() throws {
    let (base, root, store) = try workspace()
    let alias = base.appendingPathComponent("root-alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    XCTAssertThrowsError(try ShareHandoffStore(privateRoot: alias))
    let source = base.appendingPathComponent("source")
    try Data().write(to: source)
    try FileManager.default.moveItem(at: root, to: base.appendingPathComponent("old-root"))
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    XCTAssertThrowsError(try store.publish(source: source, filename: "File.txt"))
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  func testOversizedSparseSourceIsRejectedBeforeCreatingEnvelope() throws {
    let (base, root, store) = try workspace()
    let source = base.appendingPathComponent("large")
    try Data().write(to: source)
    let handle = try FileHandle(forWritingTo: source)
    try handle.truncate(atOffset: UInt64(ShareHandoffStore.maximumPayloadBytes + 1))
    try handle.close()
    XCTAssertThrowsError(try store.publish(source: source, filename: "File.txt")) {
      XCTAssertEqual($0 as? ShareHandoffError, .sizeLimit)
    }
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  func testReplacedClaimIsNeverDeletedAndReentrantClaimCannotDeliverAgain() throws {
    let (base, root, store) = try workspace()
    let source = base.appendingPathComponent("source")
    try Data("source".utf8).write(to: source)
    let id = try store.publish(source: source, filename: "File.txt")
    let claimed = root.appendingPathComponent(id.uuidString.lowercased() + ".claimed")
    let held = base.appendingPathComponent("held-original")
    XCTAssertThrowsError(
      try store.consume(id) { _, _ in
        XCTAssertThrowsError(
          try store.consume(id) { _, _ in XCTFail("Concurrent claim delivered") })
        try FileManager.default.moveItem(at: claimed, to: held)
        try Data("foreign".utf8).write(to: claimed)
      })
    XCTAssertEqual(try Data(contentsOf: claimed), Data("foreign".utf8))
    XCTAssertTrue(FileManager.default.fileExists(atPath: held.path))
  }

  func testMalformedEnvelopeAndSymlinkReadyNeverClaimOrDeleteForeignBytes() throws {
    let (base, root, store) = try workspace()
    let id = UUID()
    let ready = root.appendingPathComponent(id.uuidString.lowercased() + ".ready")
    try Data("truncated".utf8).write(to: ready)
    XCTAssertThrowsError(try store.pending())
    XCTAssertThrowsError(try store.consume(id) { _, _ in XCTFail("Invalid envelope delivered") })
    XCTAssertEqual(try Data(contentsOf: ready), Data("truncated".utf8))
    try FileManager.default.removeItem(at: ready)
    let foreign = base.appendingPathComponent("foreign")
    try Data("foreign".utf8).write(to: foreign)
    try FileManager.default.createSymbolicLink(at: ready, withDestinationURL: foreign)
    XCTAssertThrowsError(try store.pending())
    XCTAssertThrowsError(try store.consume(id) { _, _ in XCTFail("Symlink delivered") })
    XCTAssertEqual(try Data(contentsOf: foreign), Data("foreign".utf8))
  }

  func testChangedProviderFileDuringCopyRollsBackInsteadOfPublishingReplacement() throws {
    let (base, root, store) = try workspace()
    let source = base.appendingPathComponent("source")
    try Data(repeating: 1, count: 100_000).write(to: source)
    var checks = 0
    XCTAssertThrowsError(
      try store.publish(source: source, filename: "File.txt") {
        checks += 1
        if checks == 3 { try Data(repeating: 2, count: 100_000).write(to: source) }
      })
    XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  private enum SyntheticFailure: Error { case stop }
  private func workspace() throws -> (URL, URL, ShareHandoffStore) {
    // Foundation may strip /private and reintroduce the /var symlink on Darwin.
    let temporaryDirectory = FileManager.default.temporaryDirectory
    let canonicalPath = try XCTUnwrap(Darwin.realpath(temporaryDirectory.path, nil))
    defer { free(canonicalPath) }
    let base = URL(fileURLWithPath: String(cString: canonicalPath), isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: base) }
    let root = base.appendingPathComponent("Handoff", isDirectory: true)
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    return (base, root, try ShareHandoffStore(privateRoot: root))
  }
}
