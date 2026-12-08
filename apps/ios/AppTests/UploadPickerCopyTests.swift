#if DEBUG
  import Darwin
  import Foundation
  import XCTest

  @testable import Raiun

  /// Synthetic container boundaries test receipt cleanup, not document-picker delivery.
  @MainActor
  final class UploadPickerCopyTests: XCTestCase {
    private let account = "A1111111-1111-4111-8111-111111111111"
    private let otherAccount = "B2222222-2222-4222-8222-222222222222"

    func testAcceptedCopyHasPrivateReceiptBeforeHandoffAndPreservesOriginal() throws {
      let root = try container()
      let original = try file(root, "Documents/original.txt")
      let picked = try file(root, "tmp/import/picked.txt")
      let store = UploadPickerCopies(testContainer: root)

      let copy = try store.accept(url: picked, accountID: account)

      let receipt = receiptURL(root, copy)
      XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.path))
      let attributes = try FileManager.default.attributesOfItem(atPath: receipt.path)
      try assertCompleteFileProtectionIfObservable(attributes)
      XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
      let receiptRoot = receipt.deletingLastPathComponent().deletingLastPathComponent()
      XCTAssertEqual(
        try receiptRoot.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
        true)
      XCTAssertEqual(copy.url, picked)
      XCTAssertEqual(copy.size, 6)
      let copyAttributes = try FileManager.default.attributesOfItem(atPath: picked.path)
      try assertCompleteFileProtectionIfObservable(copyAttributes)
      XCTAssertEqual((copyAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
      try store.release(copy)
      XCTAssertFalse(FileManager.default.fileExists(atPath: picked.path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: receipt.path))
      XCTAssertEqual(try Data(contentsOf: original), Data("abcdef".utf8))
    }

    func testReviewRequiresOriginalCopyAndAccountEvenForIdenticalReplacementBytes() throws {
      let root = try container()
      let picked = try file(root, "tmp/picked.txt")
      let store = UploadPickerCopies(testContainer: root)
      let copy = try store.accept(url: picked, accountID: account)

      XCTAssertNoThrow(try store.requireUnchanged(copy, accountID: account))
      XCTAssertThrowsError(try store.requireUnchanged(copy, accountID: otherAccount))
      XCTAssertEqual(store.failedCount, 0)

      try Data("abcdef".utf8).write(to: picked, options: .atomic)
      XCTAssertThrowsError(try store.requireUnchanged(copy, accountID: account))
      XCTAssertThrowsError(try store.release(copy))
      XCTAssertEqual(try Data(contentsOf: picked), Data("abcdef".utf8))
    }

    func testKeepBothSuggestsOneLiteralFilenameAndRefusesNamesOverTheByteLimit() {
      XCTAssertEqual(
        PickerUploadReview.suggestedName(afterConflictWith: "report.pdf"), "report (1).pdf")
      XCTAssertEqual(PickerUploadReview.suggestedName(afterConflictWith: "report"), "report (1)")
      XCTAssertEqual(
        PickerUploadReview.suggestedName(afterConflictWith: "report (1).pdf"), "report (1) (1).pdf")
      let decomposed = "cafe\u{0301}.txt"
      let proposed = PickerUploadReview.suggestedName(afterConflictWith: decomposed)
      XCTAssertEqual(proposed.map { Data($0.utf8) }, Data("cafe\u{0301} (1).txt".utf8))
      let tooLong = String(repeating: "é", count: 127)
      XCTAssertNil(PickerUploadReview.suggestedName(afterConflictWith: tooLong))
    }

    func testAcceptedCopyAndReceiptReportCompleteProtectionOnPhysicalDevice() throws {
      try requirePhysicalFileProtectionTest()
      let root = try container()
      let picked = try file(root, "tmp/picked.txt")
      let store = UploadPickerCopies(testContainer: root)
      let copy = try store.accept(url: picked, accountID: account)
      try assertCompleteFileProtectionIfObservable(
        FileManager.default.attributesOfItem(atPath: copy.url.path))
      try assertCompleteFileProtectionIfObservable(
        FileManager.default.attributesOfItem(atPath: receiptURL(root, copy).path))
      try store.release(copy)
    }

    func testSecuringReceiptRecoversAfterProtectionChangedCtime() throws {
      let root = try container()
      let picked = try file(root, "tmp/picked")
      let copy = try UploadPickerCopies(testContainer: root).accept(url: picked, accountID: account)
      try markSecuring(root, copy)
      XCTAssertEqual(Darwin.chmod(picked.path, 0o640), 0)

      try UploadPickerCopies(testContainer: root).cleanup(accountID: account)

      XCTAssertFalse(FileManager.default.fileExists(atPath: picked.path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(root, copy).path))
    }

    func testSecuringReceiptStillRejectsContentChangeAndReplacement() throws {
      for replacement in [false, true] {
        let root = try container()
        let picked = try file(root, "tmp/picked")
        let copy = try UploadPickerCopies(testContainer: root).accept(
          url: picked, accountID: account)
        try markSecuring(root, copy)
        if replacement {
          try FileManager.default.removeItem(at: picked)
          try Data("ghijkl".utf8).write(to: picked)
        } else {
          try Data("ghijkl".utf8).write(to: picked)
          try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 123_456_789)], ofItemAtPath: picked.path
          )
        }

        XCTAssertThrowsError(
          try UploadPickerCopies(testContainer: root).cleanup(accountID: account))

        XCTAssertTrue(FileManager.default.fileExists(atPath: picked.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: receiptURL(root, copy).path))
      }
    }

    func testReadyReceiptRejectsCtimeOnlyChange() throws {
      let root = try container()
      let picked = try file(root, "tmp/picked")
      let copy = try UploadPickerCopies(testContainer: root).accept(url: picked, accountID: account)
      XCTAssertEqual(Darwin.chmod(picked.path, 0o640), 0)

      XCTAssertThrowsError(try UploadPickerCopies(testContainer: root).cleanup(accountID: account))

      XCTAssertTrue(FileManager.default.fileExists(atPath: picked.path))
      XCTAssertTrue(FileManager.default.fileExists(atPath: receiptURL(root, copy).path))
    }

    func testSecuringReceiptRejectsAnAdditionalHardlink() throws {
      let root = try container()
      let picked = try file(root, "tmp/picked")
      let copy = try UploadPickerCopies(testContainer: root).accept(url: picked, accountID: account)
      try markSecuring(root, copy)
      let link = root.appendingPathComponent("tmp/link")
      try FileManager.default.linkItem(at: picked, to: link)

      XCTAssertThrowsError(try UploadPickerCopies(testContainer: root).cleanup(accountID: account))

      XCTAssertTrue(FileManager.default.fileExists(atPath: picked.path))
      XCTAssertTrue(FileManager.default.fileExists(atPath: link.path))
      XCTAssertTrue(FileManager.default.fileExists(atPath: receiptURL(root, copy).path))
    }

    func testInboxCopyIsAcceptedAndDurableReceiptSurvivesNewManager() throws {
      let root = try container()
      let picked = try file(root, "Documents/Inbox/picked.txt")
      let copy = try UploadPickerCopies(testContainer: root).accept(url: picked, accountID: account)
      let reopened = UploadPickerCopies(testContainer: root)

      try reopened.cleanup(accountID: account)

      XCTAssertFalse(FileManager.default.fileExists(atPath: picked.path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(root, copy).path))
    }

    func testCleanupIsAccountScopedAndStartupCleansRemainingReceipts() throws {
      let root = try container()
      let first = try file(root, "tmp/first")
      let second = try file(root, "tmp/second")
      let store = UploadPickerCopies(testContainer: root)
      _ = try store.accept(url: first, accountID: account)
      _ = try store.accept(url: second, accountID: otherAccount)

      try store.cleanup(accountID: account)

      XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
      XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
      try UploadPickerCopies(testContainer: root).cleanupAll()
      XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testOriginalOutsideInboxPrefixCollisionAndOutsideContainerAreRefused() throws {
      let root = try container()
      let original = try file(root, "Documents/original.txt")
      let sibling = try file(root, "tmp-other/picked.txt")
      let outside = try file(root.deletingLastPathComponent(), "outside.txt")
      let store = UploadPickerCopies(testContainer: root)
      for url in [original, sibling, outside] {
        XCTAssertThrowsError(try store.accept(url: url, accountID: account))
        XCTAssertEqual(try Data(contentsOf: url), Data("abcdef".utf8))
      }
      XCTAssertEqual(store.failedCount, 0)
    }

    func testSymlinkAndHardlinkLeavesCannotAuthorizeOriginalDeletion() throws {
      let root = try container()
      let original = try file(root, "Documents/original.txt")
      let alias = root.appendingPathComponent("tmp/alias")
      let hardlink = root.appendingPathComponent("tmp/hardlink")
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
      try FileManager.default.linkItem(at: original, to: hardlink)
      let store = UploadPickerCopies(testContainer: root)

      XCTAssertThrowsError(try store.accept(url: alias, accountID: account))
      XCTAssertThrowsError(try store.accept(url: hardlink, accountID: account))

      XCTAssertEqual(try Data(contentsOf: original), Data("abcdef".utf8))
      XCTAssertTrue(FileManager.default.fileExists(atPath: hardlink.path))
    }

    func testSameSizeChangedFileIsPreservedAndReceiptRemainsRetryable() throws {
      let root = try container()
      let picked = try file(root, "tmp/picked")
      let store = UploadPickerCopies(testContainer: root)
      let copy = try store.accept(url: picked, accountID: account)
      try Data("ghijkl".utf8).write(to: picked)
      // Set a deterministic changed timestamp rather than relying on clock resolution.
      try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 123_456_789)], ofItemAtPath: picked.path)

      XCTAssertThrowsError(try store.release(copy))

      XCTAssertEqual(store.failedCount, 1)
      XCTAssertTrue(FileManager.default.fileExists(atPath: receiptURL(root, copy).path))
      XCTAssertEqual(try Data(contentsOf: picked), Data("ghijkl".utf8))
      XCTAssertThrowsError(try UploadPickerCopies(testContainer: root).cleanup(accountID: account))
      // Simulate separate removal of the changed synthetic file. Retry can then
      // synchronize its absence and remove only the old receipt.
      try FileManager.default.removeItem(at: picked)
      try store.retryFailed(accountID: account)
      XCTAssertEqual(store.failedCount, 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(root, copy).path))
    }

    func testAtomicReplacementAndSymlinkSwapNeverDeleteReplacementOrOriginal() throws {
      for symlink in [false, true] {
        let root = try container()
        let original = try file(root, "Documents/original.txt")
        let picked = try file(root, "tmp/picked")
        let store = UploadPickerCopies(testContainer: root)
        let copy = try store.accept(url: picked, accountID: account)
        try FileManager.default.removeItem(at: picked)
        if symlink {
          try FileManager.default.createSymbolicLink(at: picked, withDestinationURL: original)
        } else {
          try Data("replacement".utf8).write(to: picked, options: .atomic)
        }

        XCTAssertThrowsError(try store.release(copy))

        XCTAssertTrue(FileManager.default.fileExists(atPath: receiptURL(root, copy).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: picked.path))
        XCTAssertEqual(try Data(contentsOf: original), Data("abcdef".utf8))
      }
    }

    func testParentSymlinkOutsidePrivateCopyRootsIsNeverFollowedForCleanup() throws {
      let root = try container()
      let picked = try file(root, "tmp/import/picked")
      let outside = try file(root, "Documents/outside/picked")
      let store = UploadPickerCopies(testContainer: root)
      let copy = try store.accept(url: picked, accountID: account)
      let directory = picked.deletingLastPathComponent()
      let moved = root.appendingPathComponent("tmp/retained-import", isDirectory: true)
      try FileManager.default.moveItem(at: directory, to: moved)
      try FileManager.default.createSymbolicLink(
        at: directory, withDestinationURL: outside.deletingLastPathComponent())

      XCTAssertThrowsError(try store.release(copy))

      XCTAssertEqual(try Data(contentsOf: outside), Data("abcdef".utf8))
      XCTAssertTrue(FileManager.default.fileExists(atPath: receiptURL(root, copy).path))
      try FileManager.default.removeItem(at: directory)
      try FileManager.default.moveItem(at: moved, to: directory)
      try store.retryFailed()
      XCTAssertFalse(FileManager.default.fileExists(atPath: picked.path))
    }

    func testMissingTemporaryCopyCanReleaseItsDurableReceiptAfterRelaunch() throws {
      let root = try container()
      let picked = try file(root, "tmp/import/picked")
      let copy = try UploadPickerCopies(testContainer: root).accept(url: picked, accountID: account)
      try FileManager.default.removeItem(at: picked.deletingLastPathComponent())

      try UploadPickerCopies(testContainer: root).cleanup(accountID: account)

      XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(root, copy).path))
    }

    func testMalformedReceiptCannotRedirectCleanupToOriginal() throws {
      let root = try container()
      let original = try file(root, "Documents/original.txt")
      let picked = try file(root, "tmp/picked")
      let copy = try UploadPickerCopies(testContainer: root).accept(url: picked, accountID: account)
      let receipt = receiptURL(root, copy)
      var record = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: receipt)) as? [String: Any])
      record["components"] = ["Documents", "original.txt"]
      try JSONSerialization.data(withJSONObject: record).write(to: receipt, options: .atomic)

      XCTAssertThrowsError(try UploadPickerCopies(testContainer: root).cleanup(accountID: account))

      XCTAssertEqual(try Data(contentsOf: original), Data("abcdef".utf8))
      XCTAssertTrue(FileManager.default.fileExists(atPath: picked.path))
      XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.path))
    }

    private func container() throws -> URL {
      let parent = FileManager.default.temporaryDirectory
        .appendingPathComponent("picker-boundary-\(UUID().uuidString)", isDirectory: true)
        .resolvingSymlinksInPath()
      let root = parent.appendingPathComponent("Container", isDirectory: true)
      for path in ["tmp", "Documents/Inbox"] {
        try FileManager.default.createDirectory(
          at: root.appendingPathComponent(path), withIntermediateDirectories: true)
      }
      addTeardownBlock { try FileManager.default.removeItem(at: parent) }
      return root
    }

    private func file(_ root: URL, _ path: String) throws -> URL {
      let url = root.appendingPathComponent(path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("abcdef".utf8).write(to: url)
      return url
    }

    private func markSecuring(_ root: URL, _ copy: UploadPickerCopy) throws {
      let receipt = receiptURL(root, copy)
      var record = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: receipt)) as? [String: Any])
      record["phase"] = "securing"
      try JSONSerialization.data(withJSONObject: record).write(to: receipt, options: .atomic)
    }

    private func receiptURL(_ root: URL, _ copy: UploadPickerCopy) -> URL {
      root.appendingPathComponent("Library/Application Support/Raiun/PickerCopies")
        .appendingPathComponent(account.lowercased())
        .appendingPathComponent(copy.id.uuidString.lowercased() + ".json")
    }
  }
#endif
