import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class CompanionNoteSaveJournalTests: XCTestCase {
  func testJournalRetainsOnlyBoundEvidenceAndReopensForTheSameSignIn() async throws {
    let root = try temporaryLibrary()
    let first = account()
    let other = account()
    let draft = try CompanionNoteDraft.prepare(
      title: "Synthetic review", category: "private-category", content: "private body café\r\n")
    let initial = CompanionNoteSaveJournal(library: root)
    try initial.begin(draft, account: first, signIn: "synthetic-user")
    let directory = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
    let serialized = try String(
      contentsOf: directory.appendingPathComponent("pending.json"), encoding: .utf8)
    XCTAssertTrue(serialized.contains(draft.title))
    for secret in [draft.content, draft.category, "private body", "synthetic-user", first.id] {
      XCTAssertFalse(serialized.contains(secret))
    }
    let reopened = CompanionNoteSaveJournal(library: root)
    XCTAssertEqual(try reopened.load(account: first, signIn: "synthetic-user")?.id, draft.id)
    XCTAssertNil(try reopened.load(account: other, signIn: "synthetic-user"))
    XCTAssertThrowsError(try reopened.load(account: first, signIn: "different-user"))
    let differentServer = CloudAccount(
      id: first.id, server: URL(string: "https://other.example.test")!, displayName: "Synthetic")
    XCTAssertThrowsError(try reopened.load(account: differentServer, signIn: "synthetic-user"))
    XCTAssertThrowsError(
      try reopened.finishVerified(UUID(), account: first, signIn: "synthetic-user"))
    XCTAssertEqual(try reopened.load(account: first, signIn: "synthetic-user")?.id, draft.id)
    try reopened.finishVerified(draft.id, account: first, signIn: "synthetic-user")
    XCTAssertNil(try reopened.load(account: first, signIn: "synthetic-user"))
  }

  func testPendingEvidenceCannotBeReplacedAndRemovingOneAccountLeavesTheOther() async throws {
    let first = account()
    let other = account()
    let root = try temporaryLibrary()
    let journal = CompanionNoteSaveJournal(library: root)
    let one = try CompanionNoteDraft.prepare(title: "One", category: "", content: "")
    let two = try CompanionNoteDraft.prepare(title: "Two", category: "", content: "")
    try journal.begin(one, account: first, signIn: "same-name")
    XCTAssertThrowsError(try journal.begin(two, account: first, signIn: "same-name")) {
      XCTAssertEqual($0 as? CompanionNotesError, .saveUncertain)
    }
    try journal.begin(two, account: other, signIn: "same-name")
    try journal.removeAccount(first.id)
    try journal.removeAccount(first.id)
    XCTAssertNil(try journal.load(account: first, signIn: "same-name"))
    XCTAssertEqual(try journal.load(account: other, signIn: "same-name")?.id, two.id)
  }

  private func account() -> CloudAccount {
    CloudAccount(
      id: UUID().uuidString, server: URL(string: "https://cloud.example.test/install")!,
      displayName: "Synthetic")
  }

  private func temporaryLibrary() throws -> URL {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: path) }
    return path
  }
}
