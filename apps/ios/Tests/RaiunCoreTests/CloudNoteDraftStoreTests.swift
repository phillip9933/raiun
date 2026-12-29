import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class CloudNoteDraftStoreTests: XCTestCase {
  private let account = CloudAccount(
    id: "11111111-1111-4111-8111-111111111111",
    server: URL(string: "https://cloud.example.test/install")!, displayName: "Synthetic")
  private let original = Data("{ \"type\": \"doc\", \"content\": [] }\r\n".utf8)
  private let edit = Data("{\"type\":\"doc\",\"content\":[\"cafe\u{301}\"]}".utf8)

  func testVersionedNotePreservesOpaqueBytesAndRejectsIneligibleSourcesAndSnapshots() async throws {
    let item = item()
    let note = try note(item)
    XCTAssertEqual(note.encodedBytes, original)
    XCTAssertFalse(note.hasChanges)
    XCTAssertFalse(try note.replacingSnapshot(original).hasChanges)
    XCTAssertEqual(try note.replacingSnapshot(edit).encodedBytes, edit)
    XCTAssertEqual(try note.replacingSnapshot(edit).baseETag, note.baseETag)
    XCTAssertEqual(VersionedCloudNote.maximumBytes, 262_144)
    XCTAssertEqual(VersionedCloudNote.contentType, "application/octet-stream")
    for invalid in [
      Data([0xef, 0xbb, 0xbf]) + edit, Data([0xff]), Data([0]),
      Data(repeating: 0x61, count: 262_145),
    ] {
      XCTAssertThrowsError(try note.replacingSnapshot(invalid))
    }
    XCTAssertThrowsError(
      try VersionedCloudNote(item: item, bytes: original, verifiedETag: "\"different\"")
    ) { XCTAssertEqual($0 as? TextEditorError, .versionMismatch) }
    XCTAssertThrowsError(
      try VersionedCloudNote(item: item, bytes: Data(), verifiedETag: "\"v1\"")
    ) { XCTAssertEqual($0 as? TextEditorError, .lengthMismatch) }
  }

  func testNoteRequiresBothExtensionsAndStrongVersionOnAnOrdinaryFile() async throws {
    for item in [
      item(name: "Note.txt"), item(path: "Note.txt"), item(etag: "W/\"v1\""),
      item(encrypted: true), item(isFolder: true), item(size: 262_145),
    ] {
      XCTAssertThrowsError(try note(item))
      XCTAssertThrowsError(try scope(item))
    }
  }

  func testReopeningAndConcurrentCASRetainDraftBasePathAndExactBytes() async throws {
    let root = try temporaryLibrary()
    let source = item()
    let scope = try scope(source)
    let store = TextDraftStore(library: root)
    let document = try note(source)
    XCTAssertNil(try store.loadCloudNote(scope))
    XCTAssertThrowsError(
      try store.saveCloudNote(
        try document.replacingSnapshot(edit), in: scope, expectedRevision: UUID())
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    let first = try store.saveCloudNote(
      try document.replacingSnapshot(edit), in: scope, expectedRevision: nil)
    let reopened = TextDraftStore(library: root)
    let saved = try XCTUnwrap(reopened.loadCloudNote(scope))
    XCTAssertEqual(saved.revision, first.revision)
    XCTAssertEqual(saved.encodedBytes, edit)
    XCTAssertEqual(saved.originalURL, source.url)
    XCTAssertTrue(saved.matchesBase(of: document))
    let next = try reopened.saveCloudNote(
      try document.replacingSnapshot(Data("{}".utf8)), in: scope, expectedRevision: first.revision)
    XCTAssertNotEqual(next.revision, first.revision)
    XCTAssertThrowsError(try store.discardCloudNote(scope, expectedRevision: first.revision)) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
    XCTAssertThrowsError(
      try store.saveCloudNote(
        try document.replacingSnapshot(edit), in: scope, expectedRevision: first.revision)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    XCTAssertEqual(try reopened.loadCloudNote(scope)?.revision, next.revision)
  }

  func testStaleVersionOrLocationRemainsRecoverableWithoutSilentlyRebasing() async throws {
    let store = try TextDraftStore(library: temporaryLibrary())
    let originalItem = item()
    let old = try scope(originalItem)
    let saved = try store.saveCloudNote(
      try note(originalItem).replacingSnapshot(edit), in: old, expectedRevision: nil)
    for changed in [item(etag: "\"v2\""), item(name: "Moved.ocnote", path: "Moved.ocnote")] {
      let newScope = try scope(changed)
      let newNote = try note(changed)
      let older = try XCTUnwrap(store.loadCloudNote(newScope))
      XCTAssertFalse(older.matchesBase(of: newNote))
      XCTAssertEqual(older.encodedBytes, edit)
      XCTAssertThrowsError(
        try store.saveCloudNote(
          try newNote.replacingSnapshot(edit), in: newScope, expectedRevision: saved.revision)
      ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    }
    XCTAssertEqual(try store.loadCloudNote(old)?.revision, saved.revision)
  }

  func testExplicitRebaseKeepsReviewedBytesOnTheExactNewBase() async throws {
    let store = try TextDraftStore(library: temporaryLibrary())
    let oldItem = item()
    let oldScope = try scope(oldItem)
    let saved = try store.saveCloudNote(
      note(oldItem).replacingSnapshot(edit), in: oldScope, expectedRevision: nil)
    let latestItem = item(etag: "\"v2\"")
    let latestScope = try scope(latestItem)
    let latest = try note(latestItem)
    XCTAssertThrowsError(
      try store.rebaseCloudNote(
        latest.replacingSnapshot(Data("{}".utf8)), in: latestScope, expectedRevision: saved.revision
      )
    )
    XCTAssertThrowsError(
      try store.rebaseCloudNote(
        latest.replacingSnapshot(edit), in: latestScope, expectedRevision: UUID())
    )
    let moved = item(name: "Moved.ocnote", path: "Moved.ocnote", etag: "\"v2\"")
    XCTAssertThrowsError(
      try store.rebaseCloudNote(
        note(moved).replacingSnapshot(edit), in: scope(moved), expectedRevision: saved.revision)
    )
    let rebased = try store.rebaseCloudNote(
      latest.replacingSnapshot(edit), in: latestScope, expectedRevision: saved.revision)
    XCTAssertEqual(rebased.encodedBytes, saved.encodedBytes)
    XCTAssertTrue(rebased.matchesBase(of: latest))
    XCTAssertNotEqual(rebased.revision, saved.revision)
    let differentRoot = CloudSpace(
      id: space.id, name: space.name, davRoot: space.davRoot, rootItemID: "different-root")
    let differentScope = try CloudNoteDraftScope(
      account: account, space: differentRoot, item: latestItem)
    XCTAssertNil(try store.loadCloudNote(differentScope))
  }

  func testNoteUsesSeparateNamespaceAndAccountRemovalPreservesOtherAccounts() async throws {
    let root = try temporaryLibrary()
    let store = TextDraftStore(library: root)
    let source = item()
    let scope = try scope(source)
    let plain = try TextDraftScope(account: account, space: space, item: source)
    let raw = try TextEditorDocument(
      item: source, bytes: original, verifiedETag: "\"v1\"", mimeType: "text/plain")
    let plainDraft = try store.save(
      try raw.replacingText("preserved"), in: plain, expectedRevision: nil)
    XCTAssertNil(try store.loadCloudNote(scope))
    let noteDraft = try store.saveCloudNote(
      try note(source).replacingSnapshot(edit), in: scope, expectedRevision: nil)
    XCTAssertEqual(try store.load(plain)?.revision, plainDraft.revision)
    XCTAssertEqual(try store.load(plain)?.text, "preserved")
    XCTAssertEqual(try store.loadCloudNote(scope)?.revision, noteDraft.revision)

    let other = CloudAccount(
      id: "22222222-2222-4222-8222-222222222222", server: account.server, displayName: "Other")
    let otherScope = try CloudNoteDraftScope(account: other, space: space, item: source)
    XCTAssertNil(try store.loadCloudNote(otherScope))
    let otherDraft = try store.saveCloudNote(
      try note(source).replacingSnapshot(edit), in: otherScope, expectedRevision: nil)
    try store.removeAccount(account.id)
    try store.removeAccount(account.id)
    XCTAssertNil(try store.load(plain))
    XCTAssertNil(try store.loadCloudNote(scope))
    XCTAssertEqual(try store.loadCloudNote(otherScope)?.revision, otherDraft.revision)
  }

  func testLatestCheckpointIsListedAfterProcessReopenAndOnlyForItsAccount() async throws {
    let root = try temporaryLibrary()
    let source = item()
    let scope = try scope(source)
    let disk = TextDraftStore(library: root)
    let initial = try note(source)
    let first = try disk.saveCloudNote(
      initial.replacingSnapshot(edit), in: scope, expectedRevision: nil)
    let lastBytes = Data("{\"type\":\"doc\",\"content\":[\"after interruption\"]}".utf8)
    let latest = try disk.saveCloudNote(
      initial.replacingSnapshot(lastBytes), in: scope, expectedRevision: first.revision)
    let transfer = UUID().uuidString
    try disk.recordNoteTransfer(transfer, in: scope, revision: latest.revision)

    let opened = TextDraftStore(library: root)
    let rows = try opened.inventory(account: account, spaces: [])
    XCTAssertFalse(rows.hasSkippedRecords)
    XCTAssertEqual(rows.drafts.map(\.id), [latest.revision])
    XCTAssertEqual(rows.drafts.first?.kind, .openCloudNote)
    XCTAssertEqual(rows.drafts.first?.transferID, transfer)
    XCTAssertEqual(try opened.loadCloudNote(scope)?.encodedBytes, lastBytes)
    let foreign = CloudAccount(id: UUID().uuidString, server: account.server, displayName: "Other")
    XCTAssertTrue(try opened.inventory(account: foreign, spaces: [space]).drafts.isEmpty)
    XCTAssertThrowsError(try opened.discardCloudNote(scope, expectedRevision: first.revision))
    XCTAssertEqual(try opened.loadCloudNote(scope)?.baseETag, "\"v1\"")
  }

  func testResumeNoteKeepsExactOfflineBytesAndDoesNotRebaseOnNewCloudVersion() async throws {
    let root = try temporaryLibrary()
    let scope = try scope(item())
    let disk = TextDraftStore(library: root)
    let initial = try note(item())
    try disk.saveCloudNote(initial.replacingSnapshot(edit), in: scope, expectedRevision: nil)
    let row = try XCTUnwrap(disk.inventory(account: account, spaces: []).drafts.first)
    let draft = try TextDraftStore(library: root).resume(row, account: account)
    XCTAssertEqual(draft.body, edit)
    let bytes = Data("{ \"type\":\"doc\", \"content\":[] }\r\n".utf8)
    let next = try disk.saveResumed(draft, body: bytes, account: account)
    XCTAssertEqual(next.body, bytes)
    XCTAssertThrowsError(try disk.saveResumed(draft, body: edit, account: account))
    let saved = try XCTUnwrap(disk.loadCloudNote(scope))
    XCTAssertEqual(saved.encodedBytes, bytes)
    XCTAssertTrue(saved.matchesBase(of: initial))
    XCTAssertFalse(try saved.matchesBase(of: note(item(etag: "\"v2\""))))
  }

  private var space: CloudSpace {
    CloudSpace(
      id: "drive", name: "Personal",
      davRoot: account.server.appendingPathComponent("dav/spaces/personal"), rootItemID: "root")
  }

  private func item(
    name: String = "Note.ocnote", path: String = "Note.ocnote", etag: String = "\"v1\"",
    encrypted: Bool = false, isFolder: Bool = false, size: Int64? = nil
  ) -> CloudItem {
    CloudItem(
      id: "note-id", name: name, url: space.davRoot.appendingPathComponent(path),
      isFolder: isFolder, size: size ?? Int64(original.count), modifiedAt: nil, etag: etag,
      isEncryptedBoundary: encrypted)
  }

  private func note(_ item: CloudItem) throws -> VersionedCloudNote {
    try VersionedCloudNote(item: item, bytes: original, verifiedETag: XCTUnwrap(item.etag))
  }

  private func scope(_ item: CloudItem) throws -> CloudNoteDraftScope {
    try CloudNoteDraftScope(account: account, space: space, item: item)
  }

  private func temporaryLibrary() throws -> URL {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: path) }
    return path
  }
}
