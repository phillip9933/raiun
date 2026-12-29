import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class TextDraftStoreTests: XCTestCase {
  private let owner = "11111111-1111-4111-8111-111111111abc"
  private let guest = "22222222-2222-4222-8222-222222222222"
  private let server = URL(string: "https://cloud.example.test/install")!

  func testDraftReopensWithExactBytesAndStaleEditorsCannotOverwriteOrDiscard() async throws {
    let root = try temporaryLibrary()
    let scope = try target(owner)
    let initial = try original(scope)
    let firstEdit = try initial.replacingText("cafe\u{301}\r\n")
    let store = TextDraftStore(library: root)
    let first = try store.save(firstEdit, in: scope, expectedRevision: nil)
    let reopened = TextDraftStore(library: root)
    let loaded = try XCTUnwrap(reopened.load(scope))
    XCTAssertEqual(loaded.revision, first.revision)
    XCTAssertTrue(loaded.hasUTF8BOM)
    XCTAssertEqual(loaded.baseETag, "\"v1\"")
    XCTAssertEqual(loaded.originalURL, scope.item.url)
    XCTAssertEqual(Data(loaded.text.utf8), Data("cafe\u{301}\r\n".utf8))
    let nextEdit = try initial.replacingText("later")
    let next = try reopened.save(nextEdit, in: scope, expectedRevision: first.revision)
    XCTAssertNotEqual(next.revision, first.revision)
    XCTAssertThrowsError(try store.save(firstEdit, in: scope, expectedRevision: first.revision)) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
    XCTAssertThrowsError(try store.discard(scope, expectedRevision: first.revision)) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
    XCTAssertEqual(try store.load(scope)?.text, "later")
    try reopened.discard(scope, expectedRevision: next.revision)
    XCTAssertNil(try store.load(scope))
  }

  func testOtherAccountsAndByteDistinctItemIDsHaveIndependentDrafts() async throws {
    let root = try temporaryLibrary()
    let store = TextDraftStore(library: root)
    let first = try target(owner, itemID: "caf\u{e9}")
    let alias = try target(owner, itemID: "cafe\u{301}")
    let secondAccount = try target(guest, itemID: "caf\u{e9}")
    let accountAlias = try target(owner.uppercased(), itemID: "caf\u{e9}")
    XCTAssertEqual(first.item.id, alias.item.id)
    for (scope, value) in [
      (first, "one"), (alias, "two"), (secondAccount, "three"), (accountAlias, "four"),
    ] {
      try store.save(try original(scope).replacingText(value), in: scope, expectedRevision: nil)
    }
    XCTAssertEqual(try store.load(first)?.text, "one")
    XCTAssertEqual(try store.load(alias)?.text, "two")
    XCTAssertEqual(try store.load(secondAccount)?.text, "three")
    try store.removeAccount(owner)
    try store.removeAccount(owner)
    XCTAssertNil(try store.load(first))
    XCTAssertNil(try store.load(alias))
    XCTAssertEqual(try store.load(secondAccount)?.text, "three")
    XCTAssertEqual(try store.load(accountAlias)?.text, "four")
  }

  func testForeignSourceAndUnchangedDocumentNeverBecomeADraft() async throws {
    let root = try temporaryLibrary()
    let store = TextDraftStore(library: root)
    let scope = try target(owner)
    let document = try original(scope)
    XCTAssertThrowsError(try store.save(document, in: scope, expectedRevision: nil)) {
      XCTAssertEqual($0 as? TextDraftError, .invalidScope)
    }
    let later = try target(owner, etag: "\"v2\"")
    XCTAssertThrowsError(
      try store.save(try document.replacingText("edit"), in: later, expectedRevision: nil)
    ) { XCTAssertEqual($0 as? TextDraftError, .invalidScope) }
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  func testCorruptAndSymlinkedDraftsAreNeitherReadNorOverwritten() async throws {
    let root = try temporaryLibrary()
    let store = TextDraftStore(library: root)
    let scope = try target(owner)
    let edit = try original(scope).replacingText("private draft")
    let revision = try store.save(edit, in: scope, expectedRevision: nil).revision
    let directory = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
    let file = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
    let corrupted = Data("malformed".utf8)
    try corrupted.write(to: file)
    XCTAssertThrowsError(try store.load(scope))
    XCTAssertThrowsError(try store.save(edit, in: scope, expectedRevision: revision))
    XCTAssertEqual(try Data(contentsOf: file), corrupted)
    let unrelated = root.appendingPathComponent("unrelated")
    try corrupted.write(to: unrelated)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: unrelated)
    XCTAssertThrowsError(try store.load(scope))
    XCTAssertThrowsError(try store.save(edit, in: scope, expectedRevision: nil))
    try store.removeAccount(owner)
    XCTAssertEqual(try Data(contentsOf: unrelated), corrupted)
  }

  func testResumeOfflinePreservesBOMAndVersionAndRejectsStaleChanges() async throws {
    let root = try temporaryLibrary()
    let account = CloudAccount(id: owner, server: server, displayName: "Synthetic")
    let other = CloudAccount(id: guest, server: server, displayName: "Other")
    let scope = try target(owner)
    let first = try TextDraftStore(library: root).save(
      original(scope).replacingText("one"), in: scope, expectedRevision: nil)
    let reopened = TextDraftStore(library: root)
    let row = try XCTUnwrap(reopened.inventory(account: account, spaces: []).drafts.first)
    XCTAssertThrowsError(try reopened.resume(row, account: other))
    let draft = try reopened.resume(row, account: account)
    XCTAssertEqual(draft.body, Data("one".utf8))
    XCTAssertEqual(draft.summary.id, first.revision)
    XCTAssertThrowsError(try reopened.saveResumed(draft, body: Data([0xff]), account: account))
    XCTAssertThrowsError(
      try reopened.saveResumed(
        draft, body: Data(repeating: 65, count: TextEditorDocument.maximumBytes), account: account))
    let edit = Data("cafe\u{301}\r\n".utf8)
    let next = try reopened.saveResumed(draft, body: edit, account: account)
    XCTAssertNotEqual(next.summary.id, first.revision)
    XCTAssertThrowsError(try reopened.resume(row, account: account))
    XCTAssertThrowsError(try reopened.saveResumed(draft, body: edit, account: account))
    let read = try XCTUnwrap(TextDraftStore(library: root).load(scope))
    XCTAssertEqual(read.encodedBytes, Data([0xef, 0xbb, 0xbf]) + edit)
    XCTAssertEqual(read.baseETag, first.baseETag)
    XCTAssertEqual(read.originalURL, first.originalURL)
    try reopened.removeAccount(owner)
    XCTAssertThrowsError(try reopened.saveResumed(next, body: edit, account: account))
    XCTAssertNil(try reopened.load(scope))
  }

  func testCheckpointNameCanBeSavedWithoutDoublingTheSuffixOrChangingTheOriginal() throws {
    let space = try target(owner).space
    for filename in ["Trip.plan.markdown", "Plan.md", "a#b.md", "?.md"] {
      let summary = ExistingDocumentDraftSummary(
        id: UUID(), space: space, itemID: "item",
        originalURL: space.davRoot.appendingPathComponent(filename),
        kind: .markdown, editedAt: .now, transferID: nil)
      let name = NewTextDraftStore.recoveryBasename(for: summary)
      XCTAssertFalse(name.isEmpty)
      XCTAssertFalse(name.contains("."))
      XCTAssertEqual(summary.filename, filename)
      XCTAssertEqual(
        try NewTextDraftStore.handoffFilename(
          basename: name, body: Data("# edit".utf8), kind: .markdown),
        name + ".md")
    }
  }

  func testResumeMarkdownFromNestedFolderDoesNotTakeOverNewTransfer() async throws {
    let root = try temporaryLibrary()
    let account = CloudAccount(id: owner, server: server, displayName: "Synthetic")
    let space = try target(owner).space
    let item = CloudItem(
      id: "markdown", name: "Plan.md", url: space.davRoot.appendingPathComponent("Tasks/Plan.md"),
      isFolder: false, size: 4, modifiedAt: nil, etag: "\"v1\"")
    let scope = try TextDraftScope(account: account, space: space, item: item)
    let disk = TextDraftStore(library: root)
    let first = try disk.save(
      original(scope).replacingText("# A"), in: scope, expectedRevision: nil)
    let row = try XCTUnwrap(disk.inventory(account: account, spaces: []).drafts.first)
    let draft = try disk.resume(row, account: account)
    XCTAssertEqual(draft.summary.kind, .markdown)
    XCTAssertEqual(draft.summary.folder, "Tasks")
    try disk.recordTransfer(UUID().uuidString, in: scope, revision: first.revision)
    XCTAssertThrowsError(try disk.saveResumed(draft, body: Data("# B".utf8), account: account))
    XCTAssertEqual(try disk.load(scope)?.text, "# A")
    let linkedRow = try XCTUnwrap(disk.inventory(account: account, spaces: []).drafts.first)
    let receipt = try XCTUnwrap(linkedRow.transferID)
    let linked = try disk.resume(linkedRow, account: account)
    let later = try disk.saveResumed(linked, body: Data("# edit".utf8), account: account)
    XCTAssertEqual(later.summary.transferID, receipt)
    XCTAssertEqual(
      try disk.inventory(account: account, spaces: []).drafts.first?.transferID, receipt)
    XCTAssertThrowsError(try disk.discard(scope, expectedRevision: first.revision))
    XCTAssertEqual(try disk.load(scope)?.text, "# edit")
  }

  private func target(_ id: String, itemID: String = "text-id", etag: String = "\"v1\"") throws
    -> TextDraftScope
  {
    let root = server.appendingPathComponent("dav/spaces/personal")
    return try TextDraftScope(
      account: CloudAccount(id: id, server: server, displayName: "Synthetic"),
      space: CloudSpace(id: "drive", name: "Personal", davRoot: root, rootItemID: "root"),
      item: CloudItem(
        id: itemID, name: "Plain.txt", url: root.appendingPathComponent("Plain.txt"),
        isFolder: false, size: 4, modifiedAt: nil, etag: etag))
  }

  private func original(_ scope: TextDraftScope) throws -> TextEditorDocument {
    try TextEditorDocument(
      item: scope.item, bytes: Data([0xef, 0xbb, 0xbf, 0x78]), verifiedETag: "\"v1\"")
  }

  private func temporaryLibrary() throws -> URL {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: path) }
    return path
  }
}
