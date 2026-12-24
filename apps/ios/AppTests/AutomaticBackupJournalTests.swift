import Foundation
import XCTest

@testable import Raiun

@MainActor
final class AutomaticBackupJournalTests: XCTestCase {
  func testReservationsSurviveReopeningAndRejectStaleConfirmations() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = UUID().uuidString
    let server = try XCTUnwrap(URL(string: "https://example.invalid"))
    let journal = try AutomaticBackupJournal(library: root, accountID: owner)
    func key(_ revision: String) -> AutomaticBackupJournal.Slot {
      journal.slot(
        server: server, spaceID: "one", baseID: "folder",
        original: server.appendingPathComponent("notes.txt"), source: ["a", "bc"],
        revision: [revision])
    }
    let slot = key("before")
    let first = try journal.plan(slot, original: "notes.txt")
    let second = try journal.plan(slot, original: "notes.txt")
    XCTAssertNotEqual(first.filename, second.filename)
    XCTAssertTrue(first.filename.hasPrefix("notes-"))
    XCTAssertTrue(first.filename.hasSuffix(".txt"))
    try journal.reserve(first)
    let reopened = try AutomaticBackupJournal(library: root, accountID: owner)
    XCTAssertThrowsError(try reopened.needsUpload(slot))
    XCTAssertThrowsError(try reopened.reserve(second))
    XCTAssertThrowsError(try reopened.confirm(second))
    try reopened.confirm(first)
    XCTAssertFalse(try journal.needsUpload(slot))
    XCTAssertThrowsError(try reopened.needsUpload(key("changed")))
    XCTAssertThrowsError(try journal.reserve(second))
    let different = journal.slot(
      server: server, spaceID: "one", baseID: "folder",
      original: server.appendingPathComponent("notes.txt"), source: ["ab", "c"],
      revision: ["before"])
    XCTAssertTrue(try journal.needsUpload(different))
    let other = try AutomaticBackupJournal(library: root, accountID: UUID().uuidString)
    XCTAssertThrowsError(try other.needsUpload(slot))
    try reopened.removeAccount()
    XCTAssertTrue(try journal.needsUpload(slot))
  }

  func testRejectsInvalidNamesAndKeepsUnicodeWithinProviderLimit() async throws {
    let owner = UUID().uuidString
    let journal = try AutomaticBackupJournal(
      library: FileManager.default.temporaryDirectory, accountID: owner)
    let server = try XCTUnwrap(URL(string: "https://example.invalid"))
    let slot = journal.slot(
      server: server, spaceID: "one", baseID: "folder", original: server,
      source: ["camera", "example"], revision: ["one"])
    XCTAssertThrowsError(try journal.plan(slot, original: "../name"))
    let name = String(repeating: "画", count: 83) + ".jpeg"
    let attempt = try journal.plan(slot, original: name)
    XCTAssertLessThanOrEqual(attempt.filename.utf8.count, 255)
    XCTAssertTrue(attempt.filename.hasSuffix(".jpeg"))
    XCTAssertTrue(attempt.filename.hasPrefix("画"))
  }

  func testFolderReservationSurvivesRestartAndRequiresTheSameParentAndChild() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = UUID().uuidString
    let server = try XCTUnwrap(URL(string: "https://example.invalid"))
    let url = server.appendingPathComponent("Photos/2026")
    let journal = try AutomaticBackupJournal(library: root, accountID: owner)
    let slot = journal.folderSlot(server: server, spaceID: "A", url: url, parentID: "parent")
    let nonce = UUID()
    try journal.reserveFolder(slot, nonce: nonce)

    let reopened = try AutomaticBackupJournal(library: root, accountID: owner)
    let same = reopened.folderSlot(
      server: server, spaceID: "A",
      url: url.appendingPathComponent("", isDirectory: true), parentID: "parent")
    let moved = reopened.folderSlot(server: server, spaceID: "A", url: url, parentID: "other")
    XCTAssertThrowsError(try reopened.reserveFolder(same, nonce: UUID()))
    XCTAssertThrowsError(try reopened.checkFolder(same, foundID: "child"))
    XCTAssertThrowsError(try reopened.confirmFolder(moved, nonce: nonce, childID: "child"))
    XCTAssertThrowsError(try reopened.confirmFolder(same, nonce: UUID(), childID: "child"))
    try reopened.confirmFolder(same, nonce: nonce, childID: "child")
    try reopened.checkFolder(slot, foundID: "child")
    XCTAssertThrowsError(try journal.checkFolder(slot, foundID: nil))
    XCTAssertThrowsError(try journal.checkFolder(slot, foundID: "replacement"))
    XCTAssertThrowsError(try journal.checkFolder(moved, foundID: "child"))
    XCTAssertThrowsError(try journal.reserveFolder(slot, nonce: UUID()))
    let unrelated = journal.folderSlot(server: server, spaceID: "B", url: url, parentID: "parent")
    try journal.checkFolder(unrelated, foundID: nil)
    try journal.removeAccount()
    try journal.checkFolder(slot, foundID: nil)
  }
}
