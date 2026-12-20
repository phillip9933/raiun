import Foundation
import XCTest

@testable import RaiunCore

final class FolderBackupSourceTests: XCTestCase {
  func testInitialPathIdentitiesIgnoreImportedDatesAndContentChanges() throws {
    let (root, _) = try directories()
    let old = root.appendingPathComponent("old.txt")
    try Data([1]).write(to: old)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: old.path)
    let initial = try FolderBackupSource.scan(root) { _, _ in false }
    let baseline = try FolderBackupProfile.baseline(for: initial)
    try Data([2, 3]).write(to: old)
    try Data([4]).write(to: root.appendingPathComponent("new.txt"))
    let current = try FolderBackupSource.scan(root) { _, _ in false }
    let oldIdentity = try FolderBackupProfile.pathIdentity(["old.txt"])
    let newIdentity = try FolderBackupProfile.pathIdentity(["new.txt"])
    XCTAssertEqual(baseline, [oldIdentity])
    XCTAssertTrue(
      try current.files.map { try FolderBackupProfile.pathIdentity($0.relativePath) }
        .contains(oldIdentity))
    XCTAssertFalse(baseline.contains(newIdentity))
    XCTAssertNotEqual(
      try FolderBackupProfile.pathIdentity(["ab", "c"]),
      try FolderBackupProfile.pathIdentity(["a", "bc"]))
    XCTAssertThrowsError(try FolderBackupProfile.pathIdentity([".. ", "../bad"]))
  }

  func testInventoryUsesRelativePathsPrunesExclusionsAndNeverFollowsLinks() throws {
    let (root, outside) = try directories()
    let privateFolder = root.appendingPathComponent("Private", isDirectory: true)
    let nested = root.appendingPathComponent("日本語", isDirectory: true)
    try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
    try Data([1, 2, 3]).write(to: root.appendingPathComponent("notes.txt"))
    try Data().write(to: nested.appendingPathComponent("empty.txt"))
    try Data([6]).write(to: privateFolder.appendingPathComponent("excluded.txt"))
    try Data([9]).write(to: outside.appendingPathComponent("outside.txt"))
    let link = root.appendingPathComponent("linked", isDirectory: false)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

    let inventory = try FolderBackupSource.scan(root) { relative, directory in
      directory && relative == ["Private"]
    }
    XCTAssertEqual(inventory.excludedEntries, 1)
    XCTAssertEqual(inventory.skippedSpecialEntries, 1)
    XCTAssertEqual(
      inventory.files.map(\.relativePath).sorted { $0.joined() < $1.joined() },
      [["notes.txt"], ["日本語", "empty.txt"]])
    XCTAssertEqual(inventory.files.map(\.size).sorted(), [0, 3])
    XCTAssertTrue(FileManager.default.fileExists(atPath: link.path))
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: outside.appendingPathComponent("outside.txt").path))
  }

  func testBoundsAndUnusableDestinationNameRefuseTheEntireInventory() throws {
    let (root, _) = try directories()
    try Data().write(to: root.appendingPathComponent("one.txt"))
    try Data().write(to: root.appendingPathComponent("two.txt"))
    XCTAssertThrowsError(try FolderBackupSource.scan(root, maximumEntries: 1) { _, _ in false }) {
      XCTAssertEqual($0 as? FolderBackupSourceError, .inventoryLimit)
    }
    try Data().write(to: root.appendingPathComponent("hidden.vault"))
    XCTAssertThrowsError(try FolderBackupSource.scan(root) { _, _ in false }) {
      XCTAssertEqual($0 as? FolderBackupSourceError, .incompleteInventory)
    }
    let accepted = try FolderBackupSource.scan(root) { path, _ in path == ["hidden.vault"] }
    XCTAssertEqual(accepted.excludedEntries, 1)
    XCTAssertEqual(accepted.files.count, 2)
  }

  func testAliasRootAndNonFileSelectionAreRefusedBeforeAnyScan() throws {
    let (root, outside) = try directories()
    let alias = root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
    XCTAssertThrowsError(
      try FolderBackupSource.scan(alias) { _, _ in
        XCTFail("An external folder alias was enumerated")
        return false
      }
    ) {
      XCTAssertEqual($0 as? FolderBackupSourceError, .invalidFolder)
    }
    XCTAssertThrowsError(
      try FolderBackupSource.capture(SearchFixtures.server, account: SearchFixtures.account)
    ) {
      XCTAssertEqual($0 as? FolderBackupSourceError, .permission)
    }
  }

  func testIncompatibleSerializedBookmarkIsRefusedBeforeResolvingProviderPath() throws {
    let payload = try JSONEncoder().encode(
      BookmarkFixture(version: 1, accountID: "different-account"))
    let source = try JSONDecoder().decode(FolderBackupSource.self, from: payload)
    XCTAssertEqual(source.description, "FolderBackupSource(<private>)")
    XCTAssertThrowsError(try source.inventory(account: SearchFixtures.account) { _, _ in false }) {
      XCTAssertEqual($0 as? FolderBackupSourceError, .wrongAccount)
    }
    let unsupported = try JSONEncoder().encode(
      BookmarkFixture(version: 2, accountID: SearchFixtures.account.id))
    let next = try JSONDecoder().decode(FolderBackupSource.self, from: unsupported)
    XCTAssertThrowsError(try next.inventory(account: SearchFixtures.account) { _, _ in false }) {
      XCTAssertEqual($0 as? FolderBackupSourceError, .invalidBookmark)
    }
  }

  func testReviewedRegularFileCopiesExactBytesWithoutEditingSource() throws {
    let (root, outside) = try directories()
    let nested = root.appendingPathComponent("Reports", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
    let leaf = nested.appendingPathComponent("note.txt")
    let bytes = Data(repeating: 41, count: 70_000)
    try bytes.write(to: leaf)
    let inventory = try FolderBackupSource.scan(root) { _, _ in false }
    let file = try XCTUnwrap(inventory.files.first)
    let copy = outside.appendingPathComponent("private-upload")
    try Data().write(to: copy)
    let destination = try FileHandle(forWritingTo: copy)
    defer { try? destination.close() }
    try UploadStaging.copyBackupFile(file, root: root, leaf: leaf, to: destination.fileDescriptor)
    XCTAssertEqual(try Data(contentsOf: copy), bytes)
    XCTAssertEqual(try Data(contentsOf: leaf), bytes)
  }

  func testReviewedFileRefusesChangedTimestampAndSymlinkedParentBeforeReading() throws {
    let (root, outside) = try directories()
    let parent = root.appendingPathComponent("Reports", isDirectory: true)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
    let leaf = parent.appendingPathComponent("note.txt")
    try Data([1]).write(to: leaf)
    let file = try XCTUnwrap(FolderBackupSource.scan(root) { _, _ in false }.files.first)
    let copy = outside.appendingPathComponent("private-upload")
    try Data().write(to: copy)
    let destination = try FileHandle(forWritingTo: copy)
    defer { try? destination.close() }
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: leaf.path)
    XCTAssertThrowsError(
      try UploadStaging.copyBackupFile(file, root: root, leaf: leaf, to: destination.fileDescriptor)
    ) {
      XCTAssertEqual($0 as? UploadStagingError, .sourceChanged)
    }
    try FileManager.default.removeItem(at: parent)
    try Data([9]).write(to: outside.appendingPathComponent("note.txt"))
    try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: outside)
    XCTAssertThrowsError(
      try UploadStaging.copyBackupFile(file, root: root, leaf: leaf, to: destination.fileDescriptor)
    ) {
      XCTAssertEqual($0 as? UploadStagingError, .invalidSource)
    }
    XCTAssertEqual(try Data(contentsOf: copy), Data())
  }

  private struct BookmarkFixture: Encodable {
    let version: Int
    let accountID: String
    let server = SearchFixtures.server
    let bookmark = Data([1])
  }

  private func directories() throws -> (URL, URL) {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = base.appendingPathComponent("selected", isDirectory: true)
    let outside = base.appendingPathComponent("outside", isDirectory: true)
    addTeardownBlock { try FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
    return (root, outside)
  }
}
