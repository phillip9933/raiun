import Foundation
import XCTest

@testable import RaiunCore

private enum OfflineTestFailure: Error { case interruptedWrite }

final class OfflineCatalogTests: XCTestCase {
  private let account = "11111111-1111-4111-8111-111111111111"
  private let otherAccount = "22222222-2222-4222-8222-222222222222"

  private func record(
    accountID: String? = nil, name: String = "Project.PDF",
    id: String = UUID().uuidString
  ) -> OfflineRecord {
    OfflineRecord(
      id: id, accountID: accountID ?? account,
      item: CloudItem(
        id: "file", name: name,
        url: URL(string: "https://cloud.example.test/dav/spaces/personal/file")!,
        isFolder: false, size: 4, modifiedAt: nil, etag: "\"v1\""),
      spaceID: "personal", savedAt: Date(timeIntervalSince1970: 1_700_000_000))
  }

  private func withRoot(_ body: (URL) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "raiun-offline-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try body(root)
  }

  private func stage(_ record: OfflineRecord, in catalog: OfflineCatalog, bytes: String = "data")
    throws -> URL
  {
    let file = try catalog.stagingURL(for: record)
    try Data(bytes.utf8).write(to: file)
    return file
  }

  func testRestartRoundTripAndOpaqueSafeExtension() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let saved = record(name: "../../Project.PDF")
      let final = try catalog.commit(saved, downloadedFile: stage(saved, in: catalog))
      XCTAssertEqual(final.lastPathComponent, saved.id.lowercased() + ".pdf")
      XCTAssertEqual(try Data(contentsOf: final), Data("data".utf8))
      let reopened = OfflineCatalog(root: root)
      XCTAssertEqual(try reopened.read(accountID: account), [saved])
      XCTAssertEqual(try reopened.fileURL(for: saved), final)
      XCTAssertTrue(try reopened.read(accountID: otherAccount).isEmpty)
    }
  }

  func testCrossAccountSourceAndTraversalAreRejected() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let first = record()
      let second = record(accountID: otherAccount)
      let source = try stage(first, in: catalog)
      XCTAssertThrowsError(try catalog.commit(second, downloadedFile: source))
      XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
      XCTAssertThrowsError(try catalog.read(accountID: "../outside"))
      XCTAssertThrowsError(try catalog.stagingURL(for: record(id: "../outside")))
      XCTAssertTrue(try catalog.read(accountID: account).isEmpty)
      XCTAssertTrue(try catalog.read(accountID: otherAccount).isEmpty)
    }
  }

  func testDuplicateIDDoesNotReplaceRegisteredFile() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let first = record()
      let final = try catalog.commit(first, downloadedFile: stage(first, in: catalog))
      XCTAssertThrowsError(try catalog.stagingURL(for: first))
      XCTAssertThrowsError(try catalog.commit(first, downloadedFile: final))
      XCTAssertEqual(try Data(contentsOf: final), Data("data".utf8))
      XCTAssertEqual(try catalog.read(accountID: account), [first])
    }
  }

  func testReplacementWriteFailurePreservesPriorEntryAndSuccessfulRetryReplacesIt() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let first = record()
      let oldFile = try catalog.commit(first, downloadedFile: stage(first, in: catalog))
      let replacement = record(name: "Updated.pdf")
      let pending = try stage(replacement, in: catalog, bytes: "next")
      let failing = OfflineCatalog(
        root: root, persist: { _, _ in throw OfflineTestFailure.interruptedWrite })
      XCTAssertThrowsError(try failing.commit(replacement, downloadedFile: pending))
      XCTAssertEqual(try catalog.read(accountID: account), [first])
      XCTAssertEqual(try Data(contentsOf: oldFile), Data("data".utf8))
      let final = try catalog.commit(
        replacement, downloadedFile: stage(replacement, in: catalog, bytes: "next"))
      XCTAssertEqual(try catalog.read(accountID: account), [replacement])
      XCTAssertEqual(try Data(contentsOf: final), Data("next".utf8))
      XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
    }
  }

  func testRefreshReplacesOnlyTheExactPreviousRecord() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let previous = record()
      let original = try catalog.commit(previous, downloadedFile: stage(previous, in: catalog))
      let candidate = record(name: "Refresh.pdf")
      let pending = try stage(candidate, in: catalog, bytes: "next")
      let result = try catalog.commit(candidate, downloadedFile: pending, replacing: previous)

      XCTAssertEqual(try catalog.read(accountID: account), [candidate])
      XCTAssertEqual(try Data(contentsOf: result), Data("next".utf8))
      XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
    }
  }

  func testRefreshCannotResurrectARemovedRecordOrOverwriteANewerDownload() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let previous = record()
      _ = try catalog.commit(previous, downloadedFile: stage(previous, in: catalog))
      let candidate = record(name: "Refresh.pdf")
      let pending = try stage(candidate, in: catalog, bytes: "late")
      try catalog.remove(previous)

      XCTAssertThrowsError(
        try catalog.commit(candidate, downloadedFile: pending, replacing: previous)
      ) {
        XCTAssertEqual($0 as? OfflineCatalogError, .invalidRecord)
      }
      XCTAssertTrue(try catalog.read(accountID: account).isEmpty)
      XCTAssertEqual(try Data(contentsOf: pending), Data("late".utf8))

      let newer = record(name: "Current.pdf")
      let current = try catalog.commit(
        newer, downloadedFile: stage(newer, in: catalog, bytes: "keep"))
      XCTAssertThrowsError(
        try catalog.commit(candidate, downloadedFile: pending, replacing: previous)
      ) {
        XCTAssertEqual($0 as? OfflineCatalogError, .invalidRecord)
      }
      XCTAssertEqual(try catalog.read(accountID: account), [newer])
      XCTAssertEqual(try Data(contentsOf: current), Data("keep".utf8))
      XCTAssertEqual(try Data(contentsOf: pending), Data("late".utf8))
    }
  }

  func testSymlinksWrongSizeAndMissingFilesNeverBecomeReadableEntries() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let saved = record()
      let pending = try catalog.stagingURL(for: saved)
      let outside = root.appendingPathComponent("unrelated")
      try Data("data".utf8).write(to: outside)
      try FileManager.default.createSymbolicLink(at: pending, withDestinationURL: outside)
      XCTAssertThrowsError(try catalog.commit(saved, downloadedFile: pending))
      try FileManager.default.removeItem(at: pending)
      try FileManager.default.linkItem(at: outside, to: pending)
      XCTAssertThrowsError(try catalog.commit(saved, downloadedFile: pending))
      try FileManager.default.removeItem(at: pending)
      try Data("bad".utf8).write(to: pending)
      XCTAssertThrowsError(try catalog.commit(saved, downloadedFile: pending))
      try Data("data".utf8).write(to: pending)
      let final = try catalog.commit(saved, downloadedFile: pending)
      try FileManager.default.removeItem(at: final)
      XCTAssertTrue(try catalog.read(accountID: account).isEmpty)
      XCTAssertThrowsError(try catalog.fileURL(for: saved))
      XCTAssertEqual(try Data(contentsOf: outside), Data("data".utf8))
    }
  }

  func testCorruptAndCrossAccountMetadataAreRejected() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let saved = record()
      _ = try catalog.commit(saved, downloadedFile: stage(saved, in: catalog))
      let index = root.appendingPathComponent(account).appendingPathComponent("catalog.json")
      let original = try Data(contentsOf: index)
      var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
      var records = try XCTUnwrap(payload["records"] as? [[String: Any]])
      records[0]["accountID"] = otherAccount
      payload["records"] = records
      try JSONSerialization.data(withJSONObject: payload).write(to: index, options: .atomic)
      XCTAssertThrowsError(try catalog.read(accountID: account))
      payload["records"] = []
      payload["pendingDeletionFiles"] = ["../../unrelated"]
      try JSONSerialization.data(withJSONObject: payload).write(to: index, options: .atomic)
      XCTAssertThrowsError(try catalog.read(accountID: account))
      try Data("invalid".utf8).write(to: index)
      XCTAssertThrowsError(try catalog.read(accountID: account))
    }
  }

  func testDeletionFailureKeepsRecoverableIntent() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let saved = record()
      let file = try catalog.commit(saved, downloadedFile: stage(saved, in: catalog))
      let heldFile = root.appendingPathComponent("held")
      let interrupted = OfflineCatalog(
        root: root,
        persist: { data, index in
          try data.write(to: index, options: .atomic)
          // A directory at the file leaf simulates a failed unlink after durable intent.
          try FileManager.default.moveItem(at: file, to: heldFile)
          try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        })
      XCTAssertThrowsError(try interrupted.remove(saved))
      try FileManager.default.removeItem(at: file)
      try FileManager.default.moveItem(at: heldFile, to: file)
      XCTAssertTrue(try OfflineCatalog(root: root).read(accountID: account).isEmpty)
      XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
  }

  func testAccountDirectorySymlinkDoesNotExposeAnotherInventory() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let other = record(accountID: otherAccount)
      let otherFile = try catalog.commit(other, downloadedFile: stage(other, in: catalog))
      try FileManager.default.createSymbolicLink(
        at: root.appendingPathComponent(account),
        withDestinationURL: root.appendingPathComponent(otherAccount))
      XCTAssertThrowsError(try catalog.read(accountID: account))
      XCTAssertThrowsError(try catalog.removeAccount(id: account))
      XCTAssertEqual(try catalog.read(accountID: otherAccount), [other])
      XCTAssertEqual(try Data(contentsOf: otherFile), Data("data".utf8))
    }
  }

  func testOrphanCleanupIsBoundedAndDoesNotRemoveActivePendingDownload() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let pending = try stage(record(), in: catalog)
      let files = root.appendingPathComponent(account).appendingPathComponent("files")
      for _ in 0..<129 {
        try Data("orphan".utf8).write(
          to: files.appendingPathComponent(UUID().uuidString.lowercased() + ".pdf"))
      }
      XCTAssertTrue(try catalog.read(accountID: account).isEmpty)
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.path).count, 1)
      XCTAssertEqual(try Data(contentsOf: pending), Data("data".utf8))
      XCTAssertTrue(try catalog.read(accountID: account).isEmpty)
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: files.path).isEmpty)
    }
  }

  func testRestartDiscardsOnlyInterruptedDownloadsForSelectedAccount() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let saved = record()
      let final = try catalog.commit(saved, downloadedFile: stage(saved, in: catalog))
      let pending = try stage(record(), in: catalog)
      let partial = pending.deletingLastPathComponent()
        .appendingPathComponent(".raiun-download-\(UUID().uuidString).partial")
      try Data("part".utf8).write(to: partial)
      let otherPending = try stage(record(accountID: otherAccount), in: catalog)
      let restarted = OfflineCatalog(root: root)
      try restarted.discardInterruptedDownloads(accountID: account)
      XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
      XCTAssertEqual(try Data(contentsOf: otherPending), Data("data".utf8))
      XCTAssertEqual(try restarted.read(accountID: account), [saved])
      XCTAssertEqual(try Data(contentsOf: final), Data("data".utf8))
    }
  }

  func testInterruptedCleanupRefusesUnknownPendingEntry() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let pending = try stage(record(), in: catalog)
      let unknown = pending.deletingLastPathComponent().appendingPathComponent("unrelated.txt")
      try Data("keep".utf8).write(to: unknown)
      XCTAssertThrowsError(try catalog.discardInterruptedDownloads(accountID: account))
      XCTAssertEqual(try Data(contentsOf: unknown), Data("keep".utf8))
      XCTAssertThrowsError(try catalog.discardInterruptedDownloads(accountID: "../outside"))
    }
  }

  func testAccountRemovalPreservesOtherAccountsAndRefusesLateCommit() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let first = record()
      let second = record(accountID: otherAccount)
      _ = try catalog.commit(first, downloadedFile: stage(first, in: catalog))
      let otherFile = try catalog.commit(second, downloadedFile: stage(second, in: catalog))
      let late = record()
      let pending = try stage(late, in: catalog)
      try catalog.removeAccount(id: account)
      XCTAssertTrue(try catalog.read(accountID: account).isEmpty)
      XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
      XCTAssertThrowsError(try catalog.stagingURL(for: late))
      XCTAssertThrowsError(try catalog.commit(late, downloadedFile: pending))
      XCTAssertEqual(try catalog.read(accountID: otherAccount), [second])
      XCTAssertEqual(try Data(contentsOf: otherFile), Data("data".utf8))
    }
  }
}
