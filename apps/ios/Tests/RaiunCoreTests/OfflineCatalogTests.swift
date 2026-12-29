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

  private func folderPin(
    id: UUID = UUID(), accountID: String? = nil, spaceID: String = "personal",
    folderID: String = "folder-id", path: String = "/dav/spaces/storage-id/Folder",
    displayName: String = "Folder"
  ) -> OfflineFolderPin {
    OfflineFolderPin(
      id: id, accountID: accountID ?? account, spaceID: spaceID, folderID: folderID,
      folderURL: URL(string: "https://cloud.example.test\(path)")!, displayName: displayName,
      pinnedAt: Date(timeIntervalSince1970: 1_700_000_000))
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

  func testSavedCopyRequiresExactCurrentRecordAndBoundedLength() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let first = record(name: "Draft.raiundraft")
      _ = try catalog.commit(first, downloadedFile: stage(first, in: catalog))
      let reopened = OfflineCatalog(root: root)
      let legacy = try XCTUnwrap(reopened.read(accountID: account).first)
      XCTAssertNil(legacy.draftHandoffOrigin)
      XCTAssertEqual(
        try reopened.readSavedCopy(legacy, accountID: account, maximumBytes: 4), Data("data".utf8))
      XCTAssertThrowsError(try reopened.readSavedCopy(legacy, accountID: account, maximumBytes: 3))
      XCTAssertThrowsError(
        try reopened.readSavedCopy(legacy, accountID: otherAccount, maximumBytes: 4))
      let next = record(name: first.item.name)
      _ = try reopened.commit(
        next, downloadedFile: stage(next, in: reopened, bytes: "next"), replacing: first)
      XCTAssertThrowsError(try reopened.readSavedCopy(legacy, accountID: account, maximumBytes: 4))
      try reopened.remove(next)
      XCTAssertThrowsError(try reopened.readSavedCopy(next, accountID: account, maximumBytes: 4))
    }
  }

  func testOnlyExplicitReadOnlyPreviewCanOpenAnExactEmptySavedFile() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let empty = OfflineRecord(
        accountID: account,
        item: CloudItem(
          id: "empty-markdown", name: "Empty.md",
          url: URL(string: "https://cloud.example.test/dav/spaces/personal/Empty.md")!,
          isFolder: false, size: 0, modifiedAt: nil, etag: "\"v1\""),
        spaceID: "personal")
      let file = try catalog.commit(empty, downloadedFile: stage(empty, in: catalog, bytes: ""))
      XCTAssertThrowsError(try catalog.readSavedCopy(empty, accountID: account, maximumBytes: 4))
      XCTAssertEqual(
        try catalog.readSavedCopy(
          empty, accountID: account, maximumBytes: 4, allowEmpty: true), Data())
      XCTAssertThrowsError(
        try catalog.readSavedCopy(
          empty, accountID: otherAccount, maximumBytes: 4, allowEmpty: true))
      try Data("changed".utf8).write(to: file)
      XCTAssertThrowsError(
        try catalog.readSavedCopy(
          empty, accountID: account, maximumBytes: 4, allowEmpty: true))
    }
  }

  func testSavedCopyRefusesAliasedRootIDsOrReplacedFileLinks() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let draft = record(name: "Draft.raiundraft")
      let server = try XCTUnwrap(URL(string: "https://cloud.example.test"))
      let folder = draft.item.url.deletingLastPathComponent()
      func package(_ rootID: String) throws -> OfflineRecord {
        let origin = try NewTextDraftOrigin(
          account: CloudAccount(id: account, server: server, displayName: "Test"),
          space: CloudSpace(
            id: draft.spaceID, name: "Personal", davRoot: folder, rootItemID: rootID,
            isPersonal: true),
          folderID: rootID, folderURL: folder, folderName: "Personal")
        return OfflineRecord(
          id: draft.id, accountID: account, item: draft.item, spaceID: draft.spaceID,
          savedAt: draft.savedAt, draftHandoffOrigin: origin)
      }
      let original = try package("caf\u{e9}")
      let file = try catalog.commit(original, downloadedFile: stage(original, in: catalog))
      let other = try package("cafe\u{301}")
      XCTAssertEqual(original, other, "Swift normalizes equivalent strings for equality")
      XCTAssertThrowsError(try catalog.readSavedCopy(other, accountID: account, maximumBytes: 4))
      XCTAssertEqual(
        try catalog.readSavedCopy(original, accountID: account, maximumBytes: 4), Data("data".utf8))
      let moved = root.appendingPathComponent("moved")
      try FileManager.default.moveItem(at: file, to: moved)
      try FileManager.default.createSymbolicLink(at: file, withDestinationURL: moved)
      XCTAssertThrowsError(try catalog.readSavedCopy(original, accountID: account, maximumBytes: 4))
      XCTAssertEqual(try Data(contentsOf: moved), Data("data".utf8))
    }
  }

  func testInspectionLookupNeverCreatesOrRepairsCatalogEntries() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let saved = record()
      XCTAssertTrue(try catalog.inspectionURLs(for: [], accountID: account).isEmpty)
      XCTAssertThrowsError(try catalog.inspectionURLs(for: [saved], accountID: account))
      XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

      let savedFile = try catalog.commit(saved, downloadedFile: stage(saved, in: catalog))
      let parent = savedFile.deletingLastPathComponent()
      let index = parent.deletingLastPathComponent().appendingPathComponent("catalog.json")
      let snapshot = try Data(contentsOf: index)
      let orphan = parent.appendingPathComponent("\(UUID().uuidString.lowercased()).txt")
      try Data("orphan".utf8).write(to: orphan)
      XCTAssertEqual(
        try catalog.inspectionURLs(for: [saved], accountID: account), [saved.id: savedFile])
      XCTAssertThrowsError(try catalog.inspectionURLs(for: [saved], accountID: otherAccount))
      try FileManager.default.removeItem(at: savedFile)

      // Unavailable paths are refused by the descriptor consumer. Lookup does not prune orphans.
      XCTAssertEqual(
        try catalog.inspectionURLs(for: [saved], accountID: account), [saved.id: savedFile])
      XCTAssertEqual(try Data(contentsOf: index), snapshot)
      XCTAssertEqual(try Data(contentsOf: orphan), Data("orphan".utf8))
    }
  }

  func testInspectionRefusesLinkedIndexesWithoutChangingThem() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let saved = record()
      let savedFile = try catalog.commit(saved, downloadedFile: stage(saved, in: catalog))
      let folder = savedFile.deletingLastPathComponent().deletingLastPathComponent()
      let index = folder.appendingPathComponent("catalog.json")
      let original = folder.appendingPathComponent("original.json")
      let data = try Data(contentsOf: index)
      let manager = FileManager.default
      try manager.moveItem(at: index, to: original)
      try manager.createSymbolicLink(at: index, withDestinationURL: original)
      XCTAssertThrowsError(try catalog.inspectionURLs(for: [saved], accountID: account))
      XCTAssertEqual(try Data(contentsOf: original), data)
      try manager.removeItem(at: index)
      try manager.linkItem(at: original, to: index)
      XCTAssertThrowsError(try catalog.inspectionURLs(for: [saved], accountID: account))
      XCTAssertEqual(try Data(contentsOf: original), data)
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

  func testPublishedReplacementRemainsVisibleUntilPreviousCopyCanBeCleanedUp() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let first = record()
      let oldFile = try catalog.commit(first, downloadedFile: stage(first, in: catalog))
      let held = root.appendingPathComponent("held")
      let replacement = record(name: "Updated.pdf")
      let staging = try stage(replacement, in: catalog, bytes: "next")
      let delayed = OfflineCatalog(
        root: root,
        persist: { data, index in
          try data.write(to: index, options: .atomic)
          try FileManager.default.moveItem(at: oldFile, to: held)
          try FileManager.default.createDirectory(at: oldFile, withIntermediateDirectories: false)
        })
      let publication = try delayed.publishDownload(
        replacement, downloadedFile: staging, expecting: .exact(first))
      XCTAssertTrue(publication.inventory.cleanupPending)
      XCTAssertEqual(publication.inventory.files, [replacement])
      XCTAssertEqual(try Data(contentsOf: held), Data("data".utf8))
      XCTAssertEqual(try Data(contentsOf: publication.url), Data("next".utf8))

      let reopened = try catalog.visibleInventory(accountID: account)
      XCTAssertEqual(reopened.files, [replacement])
      XCTAssertTrue(reopened.cleanupPending)
      XCTAssertEqual(try catalog.fileURL(for: replacement), publication.url)
      XCTAssertThrowsError(try catalog.fileURL(for: first))
      XCTAssertThrowsError(try catalog.stagingURL(for: record()))

      try FileManager.default.removeItem(at: oldFile)
      try FileManager.default.moveItem(at: held, to: oldFile)
      XCTAssertEqual(try catalog.read(accountID: account), [replacement])
      XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
      XCTAssertFalse(try catalog.visibleInventory(accountID: account).cleanupPending)
    }
  }

  func testCleanupReceiptWriteFailureDoesNotUndoCommittedReplacement() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let first = record()
      let oldFile = try catalog.commit(first, downloadedFile: stage(first, in: catalog))
      let replacement = record(name: "Updated.pdf")
      let staging = try stage(replacement, in: catalog, bytes: "next")
      var writes = 0
      let failing = OfflineCatalog(
        root: root,
        persist: { data, index in
          writes += 1
          guard writes == 1 else { throw OfflineTestFailure.interruptedWrite }
          try data.write(to: index, options: .atomic)
        })
      let publication = try failing.publishDownload(
        replacement, downloadedFile: staging, expecting: .exact(first))
      XCTAssertTrue(publication.inventory.cleanupPending)
      XCTAssertEqual(publication.inventory.files, [replacement])
      XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
      XCTAssertTrue(try failing.visibleInventory(accountID: account).cleanupPending)
      XCTAssertEqual(try catalog.read(accountID: account), [replacement])
      XCTAssertEqual(try Data(contentsOf: publication.url), Data("next".utf8))
    }
  }

  func testWriteErrorAfterAtomicPublicationReconcilesToCommittedReplacement() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let first = record()
      let oldFile = try catalog.commit(first, downloadedFile: stage(first, in: catalog))
      let replacement = record(name: "Updated.pdf")
      let staging = try stage(replacement, in: catalog, bytes: "next")
      var writes = 0
      let lateError = OfflineCatalog(
        root: root,
        persist: { data, index in
          writes += 1
          try data.write(to: index, options: .atomic)
          if writes == 1 { throw OfflineTestFailure.interruptedWrite }
        })
      let publication = try lateError.publishDownload(
        replacement, downloadedFile: staging, expecting: .exact(first))
      XCTAssertFalse(publication.inventory.cleanupPending)
      XCTAssertEqual(publication.inventory.files, [replacement])
      XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
      XCTAssertEqual(try Data(contentsOf: publication.url), Data("next".utf8))
    }
  }

  func testUnverifiablePublicationKeepsBothFilesForRecovery() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let first = record()
      let oldFile = try catalog.commit(first, downloadedFile: stage(first, in: catalog))
      let replacement = record(name: "Updated.pdf")
      let staging = try stage(replacement, in: catalog, bytes: "next")
      let index = oldFile.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("catalog.json")
      let previous = try Data(contentsOf: index)
      let failing = OfflineCatalog(
        root: root,
        persist: { _, index in
          try Data("unreadable".utf8).write(to: index, options: .atomic)
          throw OfflineTestFailure.interruptedWrite
        })
      XCTAssertThrowsError(
        try failing.publishDownload(replacement, downloadedFile: staging, expecting: .exact(first))
      ) {
        XCTAssertEqual($0 as? OfflineCatalogError, .publicationUncertain)
      }
      XCTAssertThrowsError(try catalog.visibleInventory(accountID: account))
      let leaves = try FileManager.default.contentsOfDirectory(
        at: oldFile.deletingLastPathComponent(), includingPropertiesForKeys: nil)
      XCTAssertEqual(
        try Set(leaves.map { try Data(contentsOf: $0) }),
        Set([Data("data".utf8), Data("next".utf8)]))
      try previous.write(to: index, options: .atomic)
      XCTAssertEqual(try catalog.read(accountID: account), [first])
      XCTAssertEqual(try Data(contentsOf: oldFile), Data("data".utf8))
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

  func testReviewedAdditionCannotOverwriteACopyAddedAfterReview() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let addition = record(name: "Reviewed.pdf")
      let pending = try stage(addition, in: catalog, bytes: "late")
      XCTAssertTrue(try catalog.read(accountID: account).isEmpty)

      let newer = record(name: "Current.pdf")
      let current = try catalog.commit(
        newer, downloadedFile: stage(newer, in: catalog, bytes: "keep"))
      XCTAssertThrowsError(
        try catalog.commit(addition, downloadedFile: pending, expecting: .absent)
      ) {
        XCTAssertEqual($0 as? OfflineCatalogError, .invalidRecord)
      }
      XCTAssertEqual(try catalog.read(accountID: account), [newer])
      XCTAssertEqual(try Data(contentsOf: current), Data("keep".utf8))
      XCTAssertEqual(try Data(contentsOf: pending), Data("late".utf8))

      try catalog.remove(newer)
      let saved = try catalog.commit(addition, downloadedFile: pending, expecting: .absent)
      XCTAssertEqual(try catalog.read(accountID: account), [addition])
      XCTAssertEqual(try Data(contentsOf: saved), Data("late".utf8))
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

  func testLegacyV1SnapshotWithoutPinsStillReadsAndCombinedInventoryMatches() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let saved = record()
      _ = try catalog.commit(saved, downloadedFile: stage(saved, in: catalog))
      let index = root.appendingPathComponent(account).appendingPathComponent("catalog.json")
      var legacy = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
      XCTAssertNil(legacy["folderPins"])
      legacy.removeValue(forKey: "folderPins")
      try JSONSerialization.data(withJSONObject: legacy).write(to: index, options: .atomic)

      let reopened = OfflineCatalog(root: root)
      let inventory = try reopened.readInventory(accountID: account)
      XCTAssertEqual(inventory.files, [saved])
      XCTAssertTrue(inventory.folderPins.isEmpty)
      XCTAssertEqual(try reopened.read(accountID: account), [saved])
      XCTAssertTrue(try reopened.readFolderPins(accountID: account).isEmpty)
    }
  }

  func testFolderPinPersistsAcrossRestartAndIsAccountScoped() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let pin = folderPin()
      try catalog.pinFolder(pin)

      let reopened = OfflineCatalog(root: root)
      XCTAssertEqual(try reopened.readFolderPins(accountID: account), [pin])
      XCTAssertTrue(try reopened.readFolderPins(accountID: otherAccount).isEmpty)
      let combined = try reopened.readInventory(accountID: account)
      XCTAssertTrue(combined.files.isEmpty)
      XCTAssertEqual(combined.folderPins, [pin])
    }
  }

  func testCatalogRejectsPersistedFolderPinForAnotherAccount() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      try catalog.pinFolder(folderPin())
      let index = root.appendingPathComponent(account).appendingPathComponent("catalog.json")
      var payload = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
      var pins = try XCTUnwrap(payload["folderPins"] as? [[String: Any]])
      pins[0]["accountID"] = otherAccount
      payload["folderPins"] = pins
      try JSONSerialization.data(withJSONObject: payload).write(to: index, options: .atomic)

      XCTAssertThrowsError(try OfflineCatalog(root: root).readFolderPins(accountID: account)) {
        XCTAssertEqual($0 as? OfflineCatalogError, .invalidCatalog)
      }
    }
  }

  func testFolderPinsRejectAmbiguousIDAndCanonicalLocationDuplicates() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let first = folderPin()
      try catalog.pinFolder(first)

      XCTAssertThrowsError(try catalog.pinFolder(folderPin(path: "/dav/spaces/storage-id/Else"))) {
        XCTAssertEqual($0 as? OfflineCatalogError, .duplicateRecord)
      }
      let duplicateUUID = folderPin(
        id: first.id, folderID: "distinct-id", path: "/dav/spaces/storage-id/Unrelated")
      XCTAssertThrowsError(try catalog.pinFolder(duplicateUUID)) {
        XCTAssertEqual($0 as? OfflineCatalogError, .duplicateRecord)
      }
      let explicitDefaultPort = OfflineFolderPin(
        accountID: account, spaceID: "different-space", folderID: "other-id",
        folderURL: URL(string: "https://cloud.example.test:443/dav/spaces/storage-id/Folder")!,
        displayName: "Folder")
      XCTAssertThrowsError(try catalog.pinFolder(explicitDefaultPort)) {
        XCTAssertEqual($0 as? OfflineCatalogError, .duplicateRecord)
      }
      XCTAssertEqual(try catalog.readFolderPins(accountID: account), [first])

      let customServerPort = folderPin(
        spaceID: "custom-port-space", folderID: "custom-port-id",
        path: "/dav/spaces/storage-id/Folder-on-other-port")
      let customPort = OfflineFolderPin(
        accountID: account, spaceID: customServerPort.spaceID, folderID: customServerPort.folderID,
        folderURL: URL(
          string: "https://cloud.example.test:8443/dav/spaces/storage-id/Folder-on-other-port")!,
        displayName: customServerPort.displayName)
      try catalog.pinFolder(customPort)
      XCTAssertEqual(try catalog.readFolderPins(accountID: account).count, 2)
    }
  }

  func testExactUnpinCannotRemoveNewerSameTargetPinAndPreservesSavedFile() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let saved = record()
      let storedFile = try catalog.commit(saved, downloadedFile: stage(saved, in: catalog))
      let previous = folderPin()
      try catalog.pinFolder(previous)
      try catalog.removeFolderPin(previous)

      let replacement = folderPin(displayName: "Renamed folder")
      try catalog.pinFolder(replacement)
      XCTAssertThrowsError(try catalog.removeFolderPin(previous)) {
        XCTAssertEqual($0 as? OfflineCatalogError, .invalidRecord)
      }
      XCTAssertEqual(try catalog.readFolderPins(accountID: account), [replacement])
      XCTAssertEqual(try catalog.read(accountID: account), [saved])
      XCTAssertEqual(try Data(contentsOf: storedFile), Data("data".utf8))
    }
  }

  func testFolderPinValidationAndInventoryLimit() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let invalid = [
        OfflineFolderPin(
          accountID: account, spaceID: "personal", folderID: "folder",
          folderURL: URL(string: "http://cloud.example.test/dav/spaces/storage-id/Folder")!,
          displayName: "Folder"),
        folderPin(path: "/dav/spaces/storage-id/Folder.vault", displayName: "Folder"),
        folderPin(path: "/dav/spaces/storage-id/%252e%252e/Folder"),
        folderPin(path: "/dav/spaces/storage-id/Folder?query=1"),
      ]
      for pin in invalid {
        XCTAssertThrowsError(try catalog.pinFolder(pin)) {
          XCTAssertEqual($0 as? OfflineCatalogError, .invalidRecord)
        }
      }

      for index in 0..<100 {
        try catalog.pinFolder(
          folderPin(
            folderID: "folder-\(index)", path: "/dav/spaces/storage-id/Folder-\(index)",
            displayName: "Folder \(index)"))
      }
      XCTAssertThrowsError(
        try catalog.pinFolder(
          folderPin(folderID: "overflow", path: "/dav/spaces/storage-id/Overflow"))
      ) {
        XCTAssertEqual($0 as? OfflineCatalogError, .tooManyFolderPins)
      }
      XCTAssertEqual(try catalog.readFolderPins(accountID: account).count, 100)
    }
  }

  func testRemovingAccountClearsPinsAndPreventsResurrection() throws {
    try withRoot { root in
      let catalog = OfflineCatalog(root: root)
      let pin = folderPin()
      let other = folderPin(
        accountID: otherAccount, folderID: "other-folder",
        path: "/dav/spaces/shared-id/Folder")
      try catalog.pinFolder(pin)
      try catalog.pinFolder(other)

      try catalog.removeAccount(id: account)

      XCTAssertTrue(try catalog.readFolderPins(accountID: account).isEmpty)
      XCTAssertThrowsError(try catalog.pinFolder(pin)) {
        XCTAssertEqual($0 as? OfflineCatalogError, .invalidRecord)
      }
      XCTAssertEqual(try catalog.readFolderPins(accountID: otherAccount), [other])
    }
  }
}
