import CryptoKit
import Darwin
import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class NewTextDraftStoreTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test/install")!
  private let ownerID = "11111111-1111-4111-8111-111111111abc"
  private let secondID = "22222222-2222-4222-8222-222222222222"

  func testUnnamedRecoveryIsSealedAndNeverBecomesAPublishableDraft() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let origin = try destination(for: owner)
    let key = SymmetricKey(size: .bits256)
    for (kind, source) in [
      (NewTextDraftKind.plainText, "an unnamed recovery"),
      (.markdown, "# an unnamed Markdown recovery"),
      (.openCloudNote, #"{"type":"doc","content":[{"type":"paragraph"}]}"#),
    ] {
      let body = Data(source.utf8)
      let store = NewTextDraftStore(library: library)
      let saved = try store.checkpoint(
        UUID(), expectedCheckpoint: nil, account: owner, origin: origin, kind: kind,
        basename: "", body: body, base: nil, key: key)
      let reopened = NewTextDraftStore(library: library)
      let listed = try reopened.listRecovery(account: owner, key: key)
      let exact = try XCTUnwrap(listed.available.first { $0.id == saved.id })
      XCTAssertEqual(exact.basename, "")
      XCTAssertEqual(exact.kind, kind)
      let (recovered, base) = try reopened.openRecovery(exact, account: owner, key: key)
      XCTAssertEqual(recovered.body, body)
      XCTAssertNil(base)
      XCTAssertTrue(try reopened.list(account: owner).drafts.isEmpty)
      XCTAssertThrowsError(
        try reopened.beginPublication(
          exact.id, account: owner, expectedRevision: exact.revision,
          expectedPublicationGeneration: nil, kind: kind))
      let accountRoot = try reopened.accountDirectory(owner)
      let folder = accountRoot.appendingPathComponent("recovery-v1", isDirectory: true)
      let file = draftFile(saved.id, directory: folder)
      var wire = try Data(contentsOf: file)
      XCTAssertNil(wire.range(of: body))
      wire[wire.index(before: wire.endIndex)] ^= 1
      try wire.write(to: file, options: [.atomic])
      XCTAssertThrowsError(try reopened.openRecovery(exact, account: owner, key: key))
    }
    XCTAssertEqual(
      try NewTextDraftStore(library: library).listRecovery(account: owner, key: key)
        .unreadableCount, 3)
  }

  func testRecoveryPreservesBaseAndRejectsStaleOpenOrDiscard() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let origin = try destination(for: owner)
    let key = SymmetricKey(size: .bits256)
    let store = NewTextDraftStore(library: library)
    let original = try store.create(
      account: owner, origin: origin, basename: "Initial", body: Data("saved revision".utf8))
    let id = UUID()
    let first = try store.checkpoint(
      id, expectedCheckpoint: nil, account: owner, origin: origin, kind: .plainText,
      basename: "Partial", body: Data("earlier edit".utf8), base: original.summary, key: key)
    let recent = try store.checkpoint(
      id, expectedCheckpoint: first.revision, account: owner, origin: origin, kind: .plainText,
      basename: "", body: Data("latest edit".utf8), base: original.summary, key: key)
    XCTAssertThrowsError(try store.openRecovery(first, account: owner, key: key))
    XCTAssertThrowsError(try store.discardRecovery(first, account: owner, key: key))
    XCTAssertThrowsError(try store.recoverSeparately(recent, account: owner, key: key))
    let (exact, source) = try store.openRecovery(recent, account: owner, key: key)
    XCTAssertEqual(exact.body, Data("latest edit".utf8))
    XCTAssertEqual(source?.body, original.body)
    XCTAssertEqual(source?.summary.revision, original.summary.revision)
    let saved = try store.replace(
      original.summary.id, account: owner, expectedRevision: original.summary.revision,
      basename: "Updated", body: Data("separately edited".utf8))
    XCTAssertThrowsError(try store.openRecovery(recent, account: owner, key: key)) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
    let listed = try store.listRecovery(account: owner, key: key)
    XCTAssertTrue(listed.available.isEmpty)
    XCTAssertEqual(listed.outdated.first?.revision, recent.revision)
    XCTAssertThrowsError(try store.recoverSeparately(first, account: owner, key: key))
    XCTAssertThrowsError(
      try store.recoverSeparately(recent, account: owner, key: SymmetricKey(size: .bits256)))
    let separate = try store.recoverSeparately(recent, account: owner, key: key)
    XCTAssertNotEqual(separate.summary.revision, recent.revision)
    XCTAssertThrowsError(try store.discardRecovery(recent, account: owner, key: key))
    let (detached, oldBase) = try store.openRecovery(separate.summary, account: owner, key: key)
    XCTAssertNil(oldBase)
    XCTAssertEqual(detached.body, exact.body)
    try store.discardRecovery(detached.summary, account: owner, key: key)
    XCTAssertTrue(try store.listRecovery(account: owner, key: key).outdated.isEmpty)
    XCTAssertEqual(try store.load(original.summary.id, account: owner)?.body, saved.body)
  }

  func testRecoveryChecksPublicationGenerationAndAccountScope() async throws {
    let owner = account()
    let second = account(id: secondID)
    let origin = try destination(for: owner)
    let key = SymmetricKey(size: .bits256)
    let store = try NewTextDraftStore(library: temporaryLibrary())
    let saved = try store.create(
      account: owner, origin: origin, basename: "Draft", body: Data("saved".utf8))
    let recovery = try store.checkpoint(
      UUID(), expectedCheckpoint: nil, account: owner, origin: origin, kind: .plainText,
      basename: "Draft", body: Data("unfinished edit".utf8), base: saved.summary, key: key)
    XCTAssertTrue(try store.listRecovery(account: second, key: key).available.isEmpty)
    XCTAssertThrowsError(try store.openRecovery(recovery, account: second, key: key))
    XCTAssertEqual(try store.listRecovery(account: owner, key: nil).unreadableCount, 1)
    XCTAssertThrowsError(
      try store.openRecovery(recovery, account: owner, key: SymmetricKey(size: .bits256)))
    _ = try store.beginTextPublication(
      saved.summary.id, account: owner, expectedRevision: saved.summary.revision,
      expectedPublicationGeneration: nil)
    XCTAssertThrowsError(try store.openRecovery(recovery, account: owner, key: key)) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
    try store.removeAccount(owner.id)
    XCTAssertTrue(try store.listRecovery(account: owner, key: key).outdated.isEmpty)
  }

  func testHandoffMirrorsDraftNameAndBodyValidationWithoutSaving() async throws {
    for (kind, suffix) in [
      (NewTextDraftKind.plainText, ".txt"), (.markdown, ".md"), (.openCloudNote, ".ocnote"),
    ] {
      XCTAssertEqual(
        try NewTextDraftStore.handoffFilename(
          basename: "未保存", body: Data("{}".utf8), kind: kind), "未保存" + suffix)
      for name in ["", "../outside", "bad%2fname", "duplicate.md"] {
        XCTAssertThrowsError(
          try NewTextDraftStore.handoffFilename(basename: name, body: Data(), kind: kind))
      }
      for body in [Data([0]), Data([0xff]), Data(repeating: 32, count: 256 * 1_024 + 1)] {
        XCTAssertThrowsError(
          try NewTextDraftStore.handoffFilename(basename: "draft", body: body, kind: kind))
      }
    }
    XCTAssertThrowsError(
      try NewTextDraftStore.handoffFilename(
        basename: "draft", body: Data([0xef, 0xbb, 0xbf, 123, 125]), kind: .openCloudNote))
  }

  func testMarkdownTypedStoragePublicationAndReplayProtection() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let store = NewTextDraftStore(library: library)
    let body = Data("\u{feff}# cafe\u{301}\r\n".utf8)
    let draft = try store.create(
      account: owner, origin: destination(for: owner), basename: "Readme", body: body,
      kind: .markdown)
    let id = draft.summary.id
    let revision = draft.summary.revision
    XCTAssertEqual(draft.summary.filename, "Readme.md")
    XCTAssertNil(draft.summary.publicationGeneration)
    XCTAssertNil(try store.load(id, account: owner))
    XCTAssertNil(try store.loadNote(id, account: owner))
    let directory = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil).first)
    let path = draftFile(id, directory: directory)
    let wire = try Data(contentsOf: path)
    let length = wire.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    let header = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(wire.dropFirst(4).prefix(length))) as? [String: Any])
    XCTAssertEqual(header["version"] as? Int, 4)
    XCTAssertEqual(header["kind"] as? String, "markdown")
    XCTAssertEqual(Data(wire.dropFirst(4 + length)), body)
    let reopened = NewTextDraftStore(library: library)
    XCTAssertEqual(try reopened.load(id, account: owner, kind: .markdown)?.body, body)
    XCTAssertEqual(try reopened.list(account: owner).drafts.first?.kind, .markdown)
    XCTAssertThrowsError(
      try reopened.beginTextPublication(
        id, account: owner, expectedRevision: revision, expectedPublicationGeneration: nil)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    let marker = try reopened.beginPublication(
      id, account: owner, expectedRevision: revision, expectedPublicationGeneration: nil,
      kind: .markdown)
    XCTAssertEqual(marker.filename, "Readme.md")
    XCTAssertEqual(marker.originalRevision, revision)
    let marked = try XCTUnwrap(store.load(id, account: owner, kind: .markdown))
    XCTAssertEqual(marked.summary.textPublication, marker)
    XCTAssertNil(marked.summary.notePublication)
    XCTAssertEqual(marked.summary.revision, revision)
    XCTAssertEqual(marked.body, body)
    XCTAssertNotNil(marked.summary.publicationGeneration)
    XCTAssertThrowsError(try store.discard(id, account: owner, expectedRevision: revision)) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
    let edited = try store.replace(
      id, account: owner, expectedRevision: revision, basename: "Edited", body: body,
      kind: .markdown)
    XCTAssertEqual(edited.summary.filename, "Edited.md")
    XCTAssertEqual(edited.summary.textPublication, marker)
    XCTAssertEqual(edited.summary.publicationGeneration, marked.summary.publicationGeneration)
    XCTAssertThrowsError(
      try store.clearPublication(id, account: owner, attemptID: UUID(), kind: .markdown)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    try store.clearPublication(id, account: owner, attemptID: marker.attemptID, kind: .markdown)
    let cleared = try XCTUnwrap(reopened.load(id, account: owner, kind: .markdown))
    XCTAssertNil(cleared.summary.textPublication)
    XCTAssertEqual(cleared.summary.revision, edited.summary.revision)
    XCTAssertEqual(cleared.summary.publicationGeneration, marked.summary.publicationGeneration)
    XCTAssertThrowsError(
      try reopened.beginPublication(
        id, account: owner, expectedRevision: cleared.summary.revision,
        expectedPublicationGeneration: nil, kind: .markdown)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    let retry = try reopened.beginPublication(
      id, account: owner, expectedRevision: cleared.summary.revision,
      expectedPublicationGeneration: cleared.summary.publicationGeneration, kind: .markdown)
    XCTAssertEqual(retry.filename, "Edited.md")
    XCTAssertNotEqual(retry.attemptID, marker.attemptID)
  }

  func testMarkdownRejectsLegacyTypedFormatWithoutRewritingRecord() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let store = NewTextDraftStore(library: library)
    let body = Data("# Title".utf8)
    let draft = try store.create(
      account: owner, origin: destination(for: owner), basename: "Note", body: body,
      kind: .markdown)
    let directory = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil).first)
    let path = draftFile(draft.summary.id, directory: directory)
    let wire = try Data(contentsOf: path)
    let length = wire.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    var header = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(wire.dropFirst(4).prefix(length))) as? [String: Any])
    for version in [1, 2, 3] {
      header["version"] = version
      let metadata = try JSONSerialization.data(withJSONObject: header)
      var size = UInt32(metadata.count).bigEndian
      var invalid = withUnsafeBytes(of: &size) { Data($0) }
      invalid.append(metadata)
      invalid.append(body)
      try invalid.write(to: path)
      XCTAssertEqual(try store.list(account: owner).unreadableCount, 1)
      XCTAssertThrowsError(try store.load(draft.summary.id, account: owner, kind: .markdown))
      XCTAssertEqual(try Data(contentsOf: path), invalid)
    }
  }

  func testOfflineReopenRetainsBytesAndOriginWithOptimisticRevisions() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let origin = try destination(for: owner)
    let body = Data("\u{feff}cafe\u{301}\r\n".utf8)
    let writer = NewTextDraftStore(library: library)
    let first = try writer.create(account: owner, origin: origin, basename: "Notes", body: body)
    let id = first.summary.id
    let reopened = NewTextDraftStore(library: library)
    let summary = try XCTUnwrap(reopened.list(account: owner).drafts.first)
    XCTAssertEqual(summary.filename, "Notes.txt")
    XCTAssertEqual(summary.origin.folderID, origin.folderID)
    XCTAssertEqual(summary.origin.folderURL.absoluteString, origin.folderURL.absoluteString)
    XCTAssertEqual(try reopened.load(id, account: owner)?.body, body)

    let next = try reopened.replace(
      id, account: owner, expectedRevision: summary.revision, basename: "Renamed", body: Data())
    XCTAssertEqual(next.summary.id, id)
    XCTAssertEqual(next.summary.filename, "Renamed.txt")
    XCTAssertEqual(next.summary.origin.rootID, origin.rootID)
    XCTAssertEqual(next.summary.origin.folderURL.absoluteString, origin.folderURL.absoluteString)
    XCTAssertNotEqual(next.summary.revision, summary.revision)
    XCTAssertThrowsError(
      try writer.replace(
        id, account: owner, expectedRevision: summary.revision, basename: "Stale", body: body)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    XCTAssertThrowsError(try writer.discard(id, account: owner, expectedRevision: summary.revision))
    {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
    XCTAssertEqual(try reopened.load(id, account: owner)?.body, Data())
    try reopened.discard(id, account: owner, expectedRevision: next.summary.revision)
    XCTAssertNil(try reopened.load(id, account: owner))
    XCTAssertThrowsError(
      try writer.discard(id, account: owner, expectedRevision: next.summary.revision)
    ) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
  }

  func testPlainTextWritesLegacyHeaderWithoutKind() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let store = NewTextDraftStore(library: library)
    let body = Data("Plain text\n".utf8)
    let draft = try store.create(
      account: owner, origin: destination(for: owner), basename: "Notes", body: body)
    let directory = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil).first)
    let wire = try Data(contentsOf: draftFile(draft.summary.id, directory: directory))
    let length = wire.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    let header = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(wire.dropFirst(4).prefix(length))) as? [String: Any])
    XCTAssertEqual(header["version"] as? Int, 1)
    XCTAssertNil(header["kind"])
    XCTAssertNil(header["notePublication"])
    XCTAssertEqual(Data(wire.dropFirst(4 + length)), body)
    let loaded = try XCTUnwrap(store.load(draft.summary.id, account: owner))
    XCTAssertEqual(loaded.summary.kind, .plainText)
    XCTAssertEqual(loaded.summary.basename, "Notes")
    XCTAssertNil(try store.loadNote(draft.summary.id, account: owner))
  }

  func testNoteUsesSeparateByteAccessAndPreservesRevisionAndCleanupRules() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let origin = try destination(for: owner)
    let store = NewTextDraftStore(library: library)
    let body = Data("{\"type\":\"doc\",\"content\":[],\"marker\":\"cafe\u{301}\"}\r\n".utf8)
    let first = try store.createNote(account: owner, origin: origin, basename: "Plan", body: body)
    let id = first.summary.id
    let revision = first.summary.revision
    let reopened = NewTextDraftStore(library: library)
    let summary = try XCTUnwrap(reopened.list(account: owner).drafts.first)
    XCTAssertEqual(summary.kind, .openCloudNote)
    XCTAssertEqual(summary.basename, "Plan")
    XCTAssertEqual(summary.filename, "Plan.ocnote")
    XCTAssertNil(try reopened.load(id, account: owner))
    XCTAssertEqual(try reopened.loadNote(id, account: owner)?.body, body)
    XCTAssertThrowsError(
      try store.replace(id, account: owner, expectedRevision: revision, basename: "Raw", body: body)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    for invalid in [Data([0xc3]), Data([0xef, 0xbb, 0xbf])] {
      XCTAssertThrowsError(
        try store.replaceNote(
          id, account: owner, expectedRevision: revision, basename: "Plan", body: invalid)
      ) { XCTAssertEqual($0 as? TextEditorError, .malformedUTF8) }
    }
    let next = try store.replaceNote(
      id, account: owner, expectedRevision: revision, basename: "Renamed", body: body)
    XCTAssertEqual(next.summary.filename, "Renamed.ocnote")
    XCTAssertNotEqual(next.summary.revision, revision)
    XCTAssertThrowsError(try reopened.discard(id, account: owner, expectedRevision: revision)) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
    XCTAssertEqual(try reopened.loadNote(id, account: owner)?.body, body)
    try reopened.discard(id, account: owner, expectedRevision: next.summary.revision)
    XCTAssertNil(try reopened.loadNote(id, account: owner))
    let remaining = try store.createNote(
      account: owner, origin: origin, basename: "Remaining", body: body)
    try TextDraftStore(library: library).removeAccount(owner.id)
    XCTAssertNil(try reopened.loadNote(remaining.summary.id, account: owner))
  }

  func testUnsupportedNoteHeaderRemainsUnreadableAndUnmodified() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let store = NewTextDraftStore(library: library)
    let body = Data("{}".utf8)
    let draft = try store.createNote(
      account: owner, origin: destination(for: owner), basename: "Unknown", body: body)
    let directory = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil).first)
    let path = draftFile(draft.summary.id, directory: directory)
    let wire = try Data(contentsOf: path)
    let length = wire.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    let original = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(wire.dropFirst(4).prefix(length))) as? [String: Any])
    XCTAssertEqual(original["version"] as? Int, 2)
    for (kind, version) in [("unknown", 2), ("openCloudNote", 1)] {
      var changed = original
      changed["kind"] = kind
      changed["version"] = version
      let header = try JSONSerialization.data(withJSONObject: changed)
      var size = UInt32(header.count).bigEndian
      var corrupt = withUnsafeBytes(of: &size) { Data($0) }
      corrupt.append(header)
      corrupt.append(body)
      try corrupt.write(to: path)
      XCTAssertEqual(try store.list(account: owner).unreadableCount, 1)
      XCTAssertThrowsError(try store.load(draft.summary.id, account: owner))
      XCTAssertThrowsError(try store.loadNote(draft.summary.id, account: owner))
      XCTAssertEqual(try Data(contentsOf: path), corrupt)
    }
  }

  func testReconciledPublicationRejectsIndependentlyPreparedReviewForBothKinds() async throws {
    for kind in [NewTextDraftKind.plainText, .openCloudNote] {
      let library = try temporaryLibrary()
      let owner = account()
      let store = NewTextDraftStore(library: library)
      let body = Data("{}".utf8)
      let draft: SavedNewTextDraft
      if kind == .plainText {
        draft = try store.create(
          account: owner, origin: destination(for: owner), basename: "Review", body: body)
      } else {
        draft = try store.createNote(
          account: owner, origin: destination(for: owner), basename: "Review", body: body)
      }
      let id = draft.summary.id
      let revision = draft.summary.revision
      let firstReview = draft.summary.publicationGeneration
      let secondReview = draft.summary.publicationGeneration
      XCTAssertNil(firstReview)
      let marker: NewNotePublicationMarker
      if kind == .plainText {
        marker = try store.beginTextPublication(
          id, account: owner, expectedRevision: revision,
          expectedPublicationGeneration: firstReview)
        try store.clearTextPublication(id, account: owner, attemptID: marker.attemptID)
      } else {
        marker = try store.beginNotePublication(
          id, account: owner, expectedRevision: revision,
          expectedPublicationGeneration: firstReview)
        try store.clearNotePublication(id, account: owner, attemptID: marker.attemptID)
      }
      let reopened = NewTextDraftStore(library: library)
      let restored: SavedNewTextDraft?
      if kind == .plainText {
        restored = try reopened.load(id, account: owner)
        XCTAssertThrowsError(
          try reopened.beginTextPublication(
            id, account: owner, expectedRevision: revision,
            expectedPublicationGeneration: secondReview)
        ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
      } else {
        restored = try reopened.loadNote(id, account: owner)
        XCTAssertThrowsError(
          try reopened.beginNotePublication(
            id, account: owner, expectedRevision: revision,
            expectedPublicationGeneration: secondReview)
        ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
      }
      let current = try XCTUnwrap(restored)
      XCTAssertNotNil(current.summary.publicationGeneration)
      XCTAssertEqual(current.summary.revision, revision)
      XCTAssertEqual(current.body, body)
      let edited: SavedNewTextDraft
      if kind == .plainText {
        edited = try reopened.replace(
          id, account: owner, expectedRevision: revision, basename: "Edited", body: body)
      } else {
        edited = try reopened.replaceNote(
          id, account: owner, expectedRevision: revision, basename: "Edited", body: body)
      }
      XCTAssertEqual(edited.summary.publicationGeneration, current.summary.publicationGeneration)
    }
  }

  func testTextAndMarkdownCopiesKeepExactEditsAndLeaveOriginalDraftsIndependent() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let origin = try destination(for: owner)
    let space = CloudSpace(
      id: origin.spaceID, name: origin.spaceName, davRoot: origin.rootURL,
      rootItemID: origin.rootID)
    let originals = TextDraftStore(library: library)
    let copies = NewTextDraftStore(library: library)
    let seed = Data("\u{feff}Original\r\n".utf8)
    let edits = "# cafe\u{301}\r\n"
    let expected = Data(("\u{feff}" + edits).utf8)
    let formats: [(String, NewTextDraftKind)] = [("txt", .plainText), ("md", .markdown)]

    for (suffix, kind) in formats {
      let name = "Café." + suffix
      let item = CloudItem(
        id: suffix, name: name, url: origin.folderURL.appendingPathComponent(name),
        isFolder: false, size: Int64(seed.count), modifiedAt: nil, etag: "\"v1\"")
      let original = try TextEditorDocument(item: item, bytes: seed, verifiedETag: "\"v1\"")
      let scope = try TextDraftScope(account: owner, space: space, item: item)
      let draft = try originals.save(
        original.replacingText("Earlier saved edits"), in: scope, expectedRevision: nil)
      let snapshot = try original.replacingText(edits)

      for invalid in ["Cafe\u{301}", "CAFÉ", "../Copy", "Copy." + suffix] {
        XCTAssertThrowsError(
          try copies.createTextCopy(
            account: owner, origin: origin, basename: invalid, document: snapshot)
        ) { XCTAssertEqual($0 as? NewTextDraftError, .invalidFilename) }
      }
      let copy = try copies.createTextCopy(
        account: owner, origin: origin, basename: "Review", document: snapshot)

      XCTAssertEqual(copy.summary.filename, "Review." + suffix)
      XCTAssertEqual(copy.summary.kind, kind)
      XCTAssertEqual(copy.summary.origin.folderID, origin.folderID)
      XCTAssertEqual(copy.summary.origin.folderURL, origin.folderURL)
      XCTAssertEqual(copy.body, expected)
      let reopened = NewTextDraftStore(library: library)
      XCTAssertEqual(try reopened.load(copy.summary.id, account: owner, kind: kind)?.body, expected)
      XCTAssertNil(try reopened.load(copy.summary.id, account: account(id: secondID), kind: kind))
      XCTAssertEqual(try originals.load(scope)?.revision, draft.revision)
      XCTAssertEqual(try originals.load(scope)?.text, "Earlier saved edits")
    }
    XCTAssertEqual(try copies.list(account: owner).drafts.count, formats.count)
  }

  func testTextCopyDoesNotSilentlyChangeUnsupportedSuffixes() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let origin = try destination(for: owner)
    let store = NewTextDraftStore(library: library)
    for name in ["Note.markdown", "Note.MD", "Note.json"] {
      let item = CloudItem(
        id: name, name: name, url: origin.folderURL.appendingPathComponent(name),
        isFolder: false, size: 0, modifiedAt: nil, etag: "\"v1\"")
      let document = try TextEditorDocument(item: item, bytes: Data(), verifiedETag: "\"v1\"")
      XCTAssertThrowsError(
        try store.createTextCopy(
          account: owner, origin: origin, basename: "Copy", document: document)
      ) { XCTAssertEqual($0 as? TextEditorError, .notEditable) }
    }
    XCTAssertTrue(try store.list(account: owner).drafts.isEmpty)
  }

  func testNoteCopyDraftRetainsChosenFolderAndAttemptAcrossReopen() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let source = try destination(for: owner)
    let space = CloudSpace(
      id: source.spaceID, name: source.spaceName, davRoot: source.rootURL,
      rootItemID: source.rootID)
    let archive = source.rootURL.appendingPathComponent("Archive")
    let origin = try NewTextDraftOrigin(
      account: owner, space: space, folderID: "archive", folderURL: archive,
      folderName: "Archive")
    let body = Data(#"{"type":"doc","content":[]}"#.utf8)
    let store = NewTextDraftStore(library: library)
    let draft = try store.createNote(account: owner, origin: origin, basename: "Review", body: body)
    let marker = try store.beginNotePublication(
      draft.summary.id, account: owner, expectedRevision: draft.summary.revision,
      expectedPublicationGeneration: nil)

    let reopened = try XCTUnwrap(
      NewTextDraftStore(library: library).loadNote(draft.summary.id, account: owner))
    XCTAssertEqual(reopened.summary.origin.folderID, "archive")
    XCTAssertEqual(reopened.summary.origin.folderURL, archive)
    XCTAssertNotEqual(reopened.summary.origin.folderURL, source.folderURL)
    XCTAssertEqual(reopened.summary.notePublication, marker)
    XCTAssertEqual(reopened.body, body)
  }

  func testNoteCopyRejectsEquivalentOriginalNameAndRetainsExactDistinctBytes() async throws {
    for name in ["Café", "CAFÉ", "Cafe\u{0301}", "Café.ocnote", "../Copy"] {
      XCTAssertThrowsError(
        try NewTextDraftStore.noteCopyFilename(name, differentFrom: "Café.ocnote")
      ) {
        XCTAssertEqual($0 as? NewTextDraftError, .invalidFilename)
      }
    }
    let name = "Cafe\u{0301} Copy"
    let filename = try NewTextDraftStore.noteCopyFilename(name, differentFrom: "Café.ocnote")
    XCTAssertTrue(filename.utf8.elementsEqual((name + ".ocnote").utf8))
  }

  func testPlainPublicationPromotesLegacyRecordAndRequiresMatchingReconciliation() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let store = NewTextDraftStore(library: library)
    let body = Data("\u{feff}cafe\u{301}\r\n".utf8)
    let draft = try store.create(
      account: owner, origin: destination(for: owner), basename: "Text", body: body)
    let id = draft.summary.id
    let revision = draft.summary.revision
    XCTAssertEqual(try NewTextDraftStore(library: library).load(id, account: owner)?.body, body)
    XCTAssertThrowsError(
      try store.beginTextPublication(
        id, account: owner, expectedRevision: UUID(),
        expectedPublicationGeneration: nil)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    let marker = try store.beginTextPublication(
      id, account: owner, expectedRevision: revision,
      expectedPublicationGeneration: nil)
    XCTAssertEqual(marker.filename, "Text.txt")
    XCTAssertEqual(marker.originalRevision, revision)
    let directory = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil).first)
    let wire = try Data(contentsOf: draftFile(id, directory: directory))
    let length = wire.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    let header = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(wire.dropFirst(4).prefix(length))) as? [String: Any])
    XCTAssertEqual(header["version"] as? Int, 3)
    XCTAssertEqual(header["kind"] as? String, "plainText")
    XCTAssertNil(header["notePublication"])
    XCTAssertEqual(Data(wire.dropFirst(4 + length)), body)
    let reopened = NewTextDraftStore(library: library)
    let restored = try XCTUnwrap(reopened.load(id, account: owner))
    XCTAssertEqual(restored.body, body)
    XCTAssertEqual(restored.summary.revision, revision)
    XCTAssertEqual(restored.summary.textPublication, marker)
    XCTAssertNil(restored.summary.notePublication)
    XCTAssertEqual(try reopened.list(account: owner).drafts.first?.textPublication, marker)
    XCTAssertThrowsError(
      try reopened.beginTextPublication(
        id, account: owner, expectedRevision: revision,
        expectedPublicationGeneration: nil)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    XCTAssertThrowsError(try reopened.discard(id, account: owner, expectedRevision: revision)) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
    XCTAssertThrowsError(try reopened.clearTextPublication(id, account: owner, attemptID: UUID())) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
    XCTAssertThrowsError(
      try reopened.clearNotePublication(id, account: owner, attemptID: marker.attemptID)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    let next = try reopened.replace(
      id, account: owner, expectedRevision: revision, basename: "Renamed", body: Data("next".utf8))
    XCTAssertEqual(next.summary.textPublication, marker)
    XCTAssertEqual(next.summary.publicationGeneration, restored.summary.publicationGeneration)
    XCTAssertThrowsError(
      try reopened.beginTextPublication(
        id, account: owner, expectedRevision: next.summary.revision,
        expectedPublicationGeneration: nil)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    try reopened.clearTextPublication(id, account: owner, attemptID: marker.attemptID)
    let cleared = try XCTUnwrap(store.load(id, account: owner))
    XCTAssertNil(cleared.summary.textPublication)
    XCTAssertEqual(cleared.summary.revision, next.summary.revision)
    XCTAssertEqual(cleared.body, next.body)
    let retry = try store.beginTextPublication(
      id, account: owner, expectedRevision: next.summary.revision,
      expectedPublicationGeneration: cleared.summary.publicationGeneration)
    XCTAssertNotEqual(retry.attemptID, marker.attemptID)
    XCTAssertEqual(retry.filename, "Renamed.txt")
    XCTAssertThrowsError(
      try store.clearTextPublication(id, account: owner, attemptID: marker.attemptID)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    try store.clearTextPublication(id, account: owner, attemptID: retry.attemptID)
    try store.discard(id, account: owner, expectedRevision: next.summary.revision)
    XCTAssertNil(try store.load(id, account: owner))
  }

  func testPublicationMarkerSurvivesReopenRenameAndEditsUntilMatchingClear() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let origin = try destination(for: owner)
    let store = NewTextDraftStore(library: library)
    let body = Data(#"{"type":"doc","content":[]}"#.utf8)
    let draft = try store.createNote(account: owner, origin: origin, basename: "Plan", body: body)
    let id = draft.summary.id
    let revision = draft.summary.revision
    XCTAssertNil(draft.summary.notePublication)
    XCTAssertThrowsError(
      try store.beginNotePublication(
        id, account: owner, expectedRevision: UUID(),
        expectedPublicationGeneration: nil)
    ) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
    let marker = try store.beginNotePublication(
      id, account: owner, expectedRevision: revision,
      expectedPublicationGeneration: nil)
    XCTAssertEqual(marker.filename, "Plan.ocnote")
    XCTAssertEqual(marker.originalRevision, revision)

    let reopened = NewTextDraftStore(library: library)
    let restored = try XCTUnwrap(reopened.loadNote(id, account: owner))
    XCTAssertEqual(restored.body, body)
    XCTAssertEqual(restored.summary.revision, revision)
    XCTAssertEqual(restored.summary.notePublication, marker)
    XCTAssertEqual(try reopened.list(account: owner).drafts.first?.notePublication, marker)
    XCTAssertThrowsError(
      try reopened.beginNotePublication(
        id, account: owner, expectedRevision: revision,
        expectedPublicationGeneration: nil)
    ) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }

    let replacement = Data(#"{"type":"doc","content":[{"type":"paragraph"}]}"#.utf8)
    let next = try reopened.replaceNote(
      id, account: owner, expectedRevision: revision, basename: "Renamed", body: replacement)
    XCTAssertEqual(next.summary.filename, "Renamed.ocnote")
    XCTAssertEqual(next.summary.notePublication, marker)
    XCTAssertEqual(next.summary.publicationGeneration, restored.summary.publicationGeneration)
    XCTAssertThrowsError(try reopened.clearNotePublication(id, account: owner, attemptID: UUID())) {
      XCTAssertEqual($0 as? TextDraftError, .changed)
    }
    XCTAssertEqual(try reopened.loadNote(id, account: owner)?.summary.notePublication, marker)

    try reopened.clearNotePublication(id, account: owner, attemptID: marker.attemptID)
    let cleared = try XCTUnwrap(store.loadNote(id, account: owner))
    XCTAssertNil(cleared.summary.notePublication)
    XCTAssertEqual(cleared.summary.revision, next.summary.revision)
    XCTAssertEqual(cleared.body, replacement)
    let retry = try store.beginNotePublication(
      id, account: owner, expectedRevision: next.summary.revision,
      expectedPublicationGeneration: cleared.summary.publicationGeneration)
    XCTAssertNotEqual(retry.attemptID, marker.attemptID)
    XCTAssertEqual(retry.filename, "Renamed.ocnote")
    XCTAssertThrowsError(
      try reopened.clearNotePublication(id, account: owner, attemptID: marker.attemptID)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }
    XCTAssertEqual(try reopened.loadNote(id, account: owner)?.summary.notePublication, retry)
  }

  func testPublicationMarkerDoesNotChangeDraftOrAccountDeletion() async throws {
    let library = try temporaryLibrary()
    let owner = account()
    let origin = try destination(for: owner)
    let store = NewTextDraftStore(library: library)
    let plain = try store.create(
      account: owner, origin: origin, basename: "Plain", body: Data())
    XCTAssertThrowsError(
      try store.beginNotePublication(
        plain.summary.id, account: owner, expectedRevision: plain.summary.revision,
        expectedPublicationGeneration: nil)
    ) { XCTAssertEqual($0 as? TextDraftError, .changed) }

    let note = try store.createNote(
      account: owner, origin: origin, basename: "Note", body: Data("{}".utf8))
    let id = note.summary.id
    let revision = note.summary.revision
    _ = try store.beginNotePublication(
      id, account: owner, expectedRevision: revision,
      expectedPublicationGeneration: nil)
    try store.discard(id, account: owner, expectedRevision: revision)
    XCTAssertNil(try store.loadNote(id, account: owner))

    let remaining = try store.createNote(
      account: owner, origin: origin, basename: "Remaining", body: Data("{}".utf8))
    _ = try store.beginNotePublication(
      remaining.summary.id, account: owner, expectedRevision: remaining.summary.revision,
      expectedPublicationGeneration: nil)
    try TextDraftStore(library: library).removeAccount(owner.id)
    XCTAssertTrue(try store.list(account: owner).drafts.isEmpty)
  }

  func testAccountAndServerAliasesCannotReadOrRebindDrafts() async throws {
    let library = try temporaryLibrary()
    let store = NewTextDraftStore(library: library)
    let owner = account()
    let second = account(id: secondID)
    let accountAlias = account(id: ownerID.uppercased())
    let serverAlias = account(server: "https://CLOUD.example.test/install")
    let origin = try destination(for: owner)
    let first = try store.create(account: owner, origin: origin, basename: "Owner", body: Data())
    let other = try store.create(
      account: second, origin: destination(for: second), basename: "Other", body: Data())
    XCTAssertNil(try store.load(first.summary.id, account: second))
    XCTAssertNil(try store.load(first.summary.id, account: accountAlias))
    let inventory = try store.list(account: serverAlias)
    XCTAssertTrue(inventory.drafts.isEmpty)
    XCTAssertEqual(inventory.unreadableCount, 1)
    XCTAssertThrowsError(try store.load(first.summary.id, account: serverAlias))
    XCTAssertThrowsError(
      try store.create(account: serverAlias, origin: origin, basename: "Rebound", body: Data())
    ) { XCTAssertEqual($0 as? TextDraftError, .invalidScope) }
    XCTAssertThrowsError(
      try store.discard(
        first.summary.id, account: serverAlias, expectedRevision: first.summary.revision))

    // The existing account-removal journal calls TextDraftStore.
    try TextDraftStore(library: library).removeAccount(ownerID)
    try TextDraftStore(library: library).removeAccount(ownerID)
    XCTAssertTrue(try store.list(account: owner).drafts.isEmpty)
    XCTAssertEqual(try store.load(other.summary.id, account: second)?.body, Data())
  }

  func testRejectsUnsafeNamesMalformedBodiesAndOversizeWithoutReplacingCurrentRecord()
    async throws
  {
    let store = NewTextDraftStore(library: try temporaryLibrary())
    let owner = account()
    let origin = try destination(for: owner)
    let maximum = Data(repeating: 120, count: TextEditorDocument.maximumBytes)
    let saved = try store.create(account: owner, origin: origin, basename: "最大", body: maximum)
    let id = saved.summary.id
    let revision = saved.summary.revision
    for name in ["", " ", "../escape", "side\\step", "%252F", "note.md", "note.txt", "x?x", "\0"] {
      XCTAssertThrowsError(
        try store.replace(
          id, account: owner, expectedRevision: revision, basename: name, body: Data())
      ) { XCTAssertEqual($0 as? NewTextDraftError, .invalidFilename) }
    }
    let rejectedBodies: [(Data, TextEditorError)] = [
      (Data(repeating: 120, count: maximum.count + 1), .oversized),
      (Data([0xc0, 0x80]), .malformedUTF8),
      (Data([0x00]), .binaryContent),
    ]
    for (body, failure) in rejectedBodies {
      XCTAssertThrowsError(
        try store.replace(
          id, account: owner, expectedRevision: revision, basename: "Edit", body: body)
      ) { XCTAssertEqual($0 as? TextEditorError, failure) }
    }
    XCTAssertEqual(try store.load(id, account: owner)?.body, maximum)
    XCTAssertEqual(try store.load(id, account: owner)?.summary.revision, revision)
  }

  func testAtomicReplacementFailureKeepsPredecessor() async throws {
    try XCTSkipIf(Darwin.geteuid() == 0, "This fixture requires normal filesystem permissions.")
    let library = try temporaryLibrary()
    let owner = account()
    let store = NewTextDraftStore(library: library)
    let first = try store.create(
      account: owner, origin: destination(for: owner), basename: "First", body: Data([120]))
    let directory = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil).first)
    let path = draftFile(first.summary.id, directory: directory)
    let bytes = try Data(contentsOf: path)
    let files = FileManager.default
    try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
    defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
    XCTAssertThrowsError(
      try store.replace(
        first.summary.id, account: owner, expectedRevision: first.summary.revision,
        basename: "Second", body: Data([121]))
    ) { XCTAssertEqual($0 as? TextDraftError, .localStorage) }
    XCTAssertEqual(try Data(contentsOf: path), bytes)
    XCTAssertEqual(try store.load(first.summary.id, account: owner)?.body, first.body)
  }

  func testCorruptHeaderAndBodyAreRetainedAndValidSiblingsRemainVisible() async throws {
    let library = try temporaryLibrary()
    let store = NewTextDraftStore(library: library)
    let owner = account()
    let origin = try destination(for: owner)
    let headerDraft = try store.create(
      account: owner, origin: origin, basename: "Header", body: Data([120]))
    let bodyDraft = try store.create(
      account: owner, origin: origin, basename: "Body", body: Data([120]))
    let healthy = try store.create(
      account: owner, origin: origin, basename: "Healthy", body: Data())
    let directory = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil).first)
    let headerFile = draftFile(headerDraft.summary.id, directory: directory)
    let invalidPrefix = Data([0xff, 0xff, 0xff, 0xff])
    try invalidPrefix.write(to: headerFile)
    let bodyFile = draftFile(bodyDraft.summary.id, directory: directory)
    var invalidBody = try Data(contentsOf: bodyFile)
    invalidBody[invalidBody.count - 1] = 0xff
    try invalidBody.write(to: bodyFile)
    let inventory = try store.list(account: owner)
    XCTAssertEqual(inventory.unreadableCount, 1)
    XCTAssertEqual(Set(inventory.drafts.map(\.id)), [bodyDraft.summary.id, healthy.summary.id])
    for saved in [headerDraft, bodyDraft] {
      XCTAssertThrowsError(try store.load(saved.summary.id, account: owner))
      XCTAssertThrowsError(
        try store.replace(
          saved.summary.id, account: owner, expectedRevision: saved.summary.revision,
          basename: "Replacement", body: Data()))
      XCTAssertThrowsError(
        try store.discard(
          saved.summary.id, account: owner, expectedRevision: saved.summary.revision))
    }
    XCTAssertEqual(try Data(contentsOf: headerFile), invalidPrefix)
    XCTAssertEqual(try Data(contentsOf: bodyFile), invalidBody)
  }

  func testDraftAndAccountSymlinksAreRefusedWithoutDeletingTheirTargets() async throws {
    let library = try temporaryLibrary()
    let files = FileManager.default
    let store = NewTextDraftStore(library: library)
    let owner = account()
    let saved = try store.create(
      account: owner, origin: destination(for: owner), basename: "Saved", body: Data())
    let directory = try XCTUnwrap(
      files.contentsOfDirectory(at: library, includingPropertiesForKeys: nil).first)
    let held = library.appendingPathComponent("held", isDirectory: true)
    try files.moveItem(at: directory, to: held)
    try files.createSymbolicLink(at: directory, withDestinationURL: held)
    XCTAssertThrowsError(try store.list(account: owner))
    XCTAssertThrowsError(try store.load(saved.summary.id, account: owner))
    XCTAssertThrowsError(try store.removeAccount(owner.id))
    try files.removeItem(at: directory)
    try files.moveItem(at: held, to: directory)

    let file = draftFile(saved.summary.id, directory: directory)
    let outside = library.appendingPathComponent("outside")
    try files.moveItem(at: file, to: outside)
    let original = try Data(contentsOf: outside)
    try files.createSymbolicLink(at: file, withDestinationURL: outside)
    XCTAssertThrowsError(try store.load(saved.summary.id, account: owner))
    XCTAssertEqual(try store.list(account: owner).unreadableCount, 1)
    try store.removeAccount(owner.id)
    XCTAssertEqual(try Data(contentsOf: outside), original)
  }

  func testInventoryRefusesAnOverLimitDirectory() async throws {
    let library = try temporaryLibrary()
    let store = NewTextDraftStore(library: library)
    let owner = account()
    let origin = try destination(for: owner)
    _ = try store.create(account: owner, origin: origin, basename: "Saved", body: Data())
    let directory = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil).first)
    for entry in 0..<(NewTextDraftStore.maximumRecords - 1) {
      try Data().write(to: directory.appendingPathComponent("invalid-\(entry)"))
    }
    XCTAssertEqual(
      try store.list(account: owner).unreadableCount, NewTextDraftStore.maximumRecords - 1)
    XCTAssertThrowsError(
      try store.create(account: owner, origin: origin, basename: "Another", body: Data())
    ) { XCTAssertEqual($0 as? NewTextDraftError, .inventoryLimit) }
    try Data().write(to: directory.appendingPathComponent("overflow"))
    XCTAssertThrowsError(try store.list(account: owner)) {
      XCTAssertEqual($0 as? NewTextDraftError, .inventoryLimit)
    }
  }

  func testOriginRejectsVaultAndByteDistinctAncestryAndRequiresExactRootIdentity() async throws {
    let owner = account()
    let root = server.appendingPathComponent("dav/spaces/caf\u{e9}")
    let space = CloudSpace(id: "drive", name: "Personal", davRoot: root, rootItemID: "root")
    let otherRoot = server.appendingPathComponent("dav/spaces/cafe\u{301}")
    for folder in [
      folder(at: otherRoot.appendingPathComponent("Folder")),
      folder(at: root.appendingPathComponent("private.vault/Folder")),
      folder(at: root, id: "different"),
      folder(at: root.appendingPathComponent("Folder"), id: "root"),
    ] {
      XCTAssertThrowsError(try NewTextDraftOrigin(account: owner, space: space, folder: folder))
    }
    XCTAssertNoThrow(
      try NewTextDraftOrigin(account: owner, space: space, folder: folder(at: root, id: "root")))
  }

  private func account(id: String? = nil, server address: String? = nil) -> CloudAccount {
    CloudAccount(
      id: id ?? ownerID, server: address.map { URL(string: $0)! } ?? server, displayName: "Fixture")
  }

  private func destination(for account: CloudAccount) throws -> NewTextDraftOrigin {
    let root = account.server.appendingPathComponent("dav/spaces/personal")
    let space = CloudSpace(id: "drive", name: "Personal", davRoot: root, rootItemID: "root")
    return try NewTextDraftOrigin(
      account: account, space: space, folder: folder(at: root.appendingPathComponent("Folder")))
  }

  private func folder(at url: URL, id: String = "folder") -> CloudItem {
    CloudItem(
      id: id, name: "Folder", url: url, isFolder: true, size: nil, modifiedAt: nil, etag: nil)
  }

  private func temporaryLibrary() throws -> URL {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: path) }
    return path
  }

  private func draftFile(_ id: UUID, directory: URL) -> URL {
    directory.appendingPathComponent(id.uuidString.lowercased() + ".draft")
  }
}
