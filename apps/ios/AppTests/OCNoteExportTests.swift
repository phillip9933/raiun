import Darwin
import Foundation
import RaiunCore
import Synchronization
import XCTest

@testable import Raiun

final class OCNoteExportTests: XCTestCase {
  private let bytes = Data("{\"type\":\"doc\",\"content\":[]}\r\n".utf8)

  func testTextCopiesPreserveReviewedBytesAndNeverReplaceAnExistingFile() throws {
    let folder = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let original = Data([0xef, 0xbb, 0xbf]) + Data("# Cafe\u{301}\r\n日本語\n".utf8)
    for suffix in ["txt", "md", "markdown"] {
      let document = try textDocument(original, name: "Original." + suffix)
      for (name, snapshot) in [
        ("Unchanged." + suffix, document),
        ("Edited." + suffix, try document.replacingText(document.text + "Added\r")),
      ] {
        XCTAssertEqual(
          try OCNoteExport.saveTextSelection(
            document: snapshot, basename: name, selection: [folder],
            provider: fixtureProvider(), requireCurrent: {}), name)
        let target = folder.appendingPathComponent(name)
        XCTAssertEqual(try Data(contentsOf: target), snapshot.encodedBytes)
        XCTAssertThrowsError(
          try OCNoteExport.saveTextSelection(
            document: snapshot, basename: name, selection: [folder],
            provider: fixtureProvider(), requireCurrent: {})
        ) {
          XCTAssertEqual($0 as? OCNoteExportError, .destinationExists)
        }
        XCTAssertEqual(try Data(contentsOf: target), snapshot.encodedBytes)
      }
    }
  }

  func testTextNamesAreTypedAndInvalidNamesNeverAcquireAProviderGrant() throws {
    let folder = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let provider = OCNoteExport.Provider(
      startAccess: { _ in
        XCTFail("Invalid text acquired access.")
        return false
      },
      stopAccess: { _ in XCTFail("Unexpected scope release.") },
      coordinate: { _, _ in
        XCTFail("Invalid text reached coordination.")
        return false
      })
    for (source, name) in [
      ("source.txt", "Copy.md"), ("source.md", "Copy.txt"),
      ("source.markdown", "Copy.md"), ("source.json", "Copy.json"),
      ("source.txt", ".txt"), ("source.txt", "../Copy.txt"),
      ("source.txt", "Copy.txt "), ("source.txt", "a:b.txt"),
      ("source.txt", String(repeating: "n", count: 256) + ".txt"),
    ] {
      let document = try textDocument(Data("text".utf8), name: source)
      XCTAssertThrowsError(
        try OCNoteExport.saveTextSelection(
          document: document, basename: name, selection: [folder], provider: provider,
          requireCurrent: {})
      ) {
        XCTAssertEqual($0 as? OCNoteExportError, .invalidName)
      }
    }
    XCTAssertEqual(try names(in: folder), [])
  }

  private func textDocument(_ bytes: Data, name: String) throws -> TextEditorDocument {
    let item = CloudItem(
      id: "synthetic-text", name: name,
      url: URL(string: "https://cloud.example.test/dav/spaces/storage/source.txt")!,
      isFolder: false, size: Int64(bytes.count), modifiedAt: nil, etag: "\"v1\"",
      isEncryptedBoundary: false)
    return try TextEditorDocument(item: item, bytes: bytes, verifiedETag: "\"v1\"")
  }

  func testSaveCopiesExactBytesAndLeavesSourceAndExistingFileAlone() throws {
    let folder = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appendingPathComponent("Imported.ocnote")
    try bytes.write(to: source)
    let provider = OCNoteExport.Provider(
      startAccess: { $0 == folder }, stopAccess: { _ in },
      coordinate: OCNoteExport.Provider.system.coordinate)

    XCTAssertEqual(try save("Copy.ocnote", to: folder, provider: provider), "Copy.ocnote")
    XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Copy.ocnote")), bytes)
    XCTAssertThrowsError(try save("Imported.ocnote", to: folder, provider: provider)) {
      XCTAssertEqual($0 as? OCNoteExportError, .destinationExists)
    }
    XCTAssertEqual(try Data(contentsOf: source), bytes)
    XCTAssertEqual(try names(in: folder), ["Copy.ocnote", "Imported.ocnote"])
  }

  func testSymlinkDestinationAndFilesystemCaseAliasesRemainIntact() throws {
    let folder = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let original = folder.appendingPathComponent("Original.ocnote")
    let alias = folder.appendingPathComponent("Alias.ocnote")
    try bytes.write(to: original)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
    let provider = fixtureProvider()

    XCTAssertThrowsError(try save("Alias.ocnote", to: folder, provider: provider)) {
      XCTAssertEqual($0 as? OCNoteExportError, .destinationExists)
    }
    let caseVariant = folder.appendingPathComponent("original.ocnote")
    if FileManager.default.fileExists(atPath: caseVariant.path) {
      XCTAssertThrowsError(try save(caseVariant.lastPathComponent, to: folder, provider: provider))
      {
        XCTAssertEqual($0 as? OCNoteExportError, .destinationExists)
      }
    }
    XCTAssertEqual(
      try FileManager.default.destinationOfSymbolicLink(atPath: alias.path), original.path)
    XCTAssertEqual(try Data(contentsOf: original), bytes)
    XCTAssertEqual(try names(in: folder), ["Alias.ocnote", "Original.ocnote"])
  }

  func testInvalidNamesAndNonSingleSelectionNeverAcquireGrant() throws {
    let folder = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let provider = OCNoteExport.Provider(
      startAccess: { _ in
        XCTFail("Invalid input acquired access.")
        return false
      },
      stopAccess: { _ in XCTFail("Unexpected scope release.") },
      coordinate: { _, _ in
        XCTFail("Invalid input reached coordination.")
        return false
      })
    for name in [
      "", ".ocnote", "../Escape.ocnote", "a/b.ocnote", "a\\b.ocnote",
      "a:b.ocnote", "text.json", "copy.ocnote ", "n\u{0000}.ocnote",
      String(repeating: "n", count: 256) + ".ocnote",
    ] {
      XCTAssertThrowsError(try save(name, to: folder, provider: provider)) {
        XCTAssertEqual($0 as? OCNoteExportError, .invalidName)
      }
    }
    for selection in [[], [folder, folder]] {
      XCTAssertThrowsError(
        try OCNoteExport.saveSelection(
          bytes: bytes, basename: "Copy.ocnote", selection: selection, provider: provider,
          requireCurrent: {})
      ) {
        XCTAssertEqual($0 as? OCNoteExportError, .invalidFolder)
      }
    }
    XCTAssertEqual(try names(in: folder), [])
  }

  func testDifferentCoordinatedFolderAndSymlinkFolderCannotReceiveAStage() throws {
    let folder = try fixtureDirectory()
    let other = try fixtureDirectory()
    defer {
      try? FileManager.default.removeItem(at: folder)
      try? FileManager.default.removeItem(at: other)
    }
    let symlink = folder.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: other)
    for candidate in [other, symlink] {
      let provider = fixtureProvider(replacement: candidate)
      XCTAssertThrowsError(try save("Copy.ocnote", to: folder, provider: provider)) {
        XCTAssertEqual($0 as? OCNoteExportError, .invalidFolder)
      }
    }
    XCTAssertEqual(try names(in: folder), ["link"])
    XCTAssertEqual(try names(in: other), [])
  }

  func testRevocationWhileStagedCleansOnlyStageAndPreventsPublication() throws {
    let folder = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let unrelated = folder.appendingPathComponent(".raiun-unrelated.partial")
    try bytes.write(to: unrelated)
    let provider = fixtureProvider()

    XCTAssertThrowsError(
      try save("Copy.ocnote", to: folder, provider: provider) {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        if names.count > 1 { throw CancellationError() }
      }
    ) {
      XCTAssertTrue($0 is CancellationError)
    }
    XCTAssertEqual(try names(in: folder), [unrelated.lastPathComponent])
    XCTAssertEqual(try Data(contentsOf: unrelated), bytes)
  }

  func testReplacedStageIsPreservedAndReportedAsCleanupFailure() throws {
    let folder = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let provider = fixtureProvider()
    let sentinel = Data([42])

    XCTAssertThrowsError(
      try save("Copy.ocnote", to: folder, provider: provider) {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        guard let stage = names.first else { return }
        let url = folder.appendingPathComponent(stage)
        try FileManager.default.removeItem(at: url)
        try sentinel.write(to: url)
        throw CancellationError()
      }
    ) {
      XCTAssertEqual($0 as? OCNoteExportError, .cleanupFailed(publishMayHaveOccurred: false))
    }
    let remaining = try names(in: folder)
    XCTAssertEqual(remaining.count, 1)
    XCTAssertTrue(remaining.first?.hasSuffix(".partial") == true)
    let name = try XCTUnwrap(remaining.first)
    XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), sentinel)
  }

  func testPostCommitRevocationReportsUncertaintyAndNeverDeletesFinal() throws {
    let folder = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let scope = ExportScopeFixture()
    let provider = OCNoteExport.Provider(
      startAccess: { scope.started($0) },
      stopAccess: { scope.finished($0) },
      coordinate: { url, access in
        access(url)
        scope.revoked.withLock { $0 = true }
        return true
      })
    XCTAssertThrowsError(
      try save("Copy.ocnote", to: folder, provider: provider) {
        if scope.revoked.withLock({ $0 }) { throw CancellationError() }
      }
    ) {
      XCTAssertEqual($0 as? OCNoteExportError, .publishUncertain)
    }
    XCTAssertEqual(scope.access.withLock { $0 }, [folder, folder])
    XCTAssertEqual(try names(in: folder), ["Copy.ocnote"])
    XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Copy.ocnote")), bytes)
  }

  #if RAIUN_VAULT_LINKED
    func testPickerSeparatesFailuresFromCancellation() {
      XCTAssertFalse(VaultFileExport.isPickerFailure(CancellationError()))
      XCTAssertFalse(VaultFileExport.isPickerFailure(CocoaError(.userCancelled)))
      XCTAssertTrue(VaultFileExport.isPickerFailure(CocoaError(.fileReadNoPermission)))
    }

    func testVaultExportOffersOnlySupportedFileNames() {
      XCTAssertTrue(OCNoteExport.VaultDestination.supports("Receipt 01.pdf"))
      for name in [".hidden", "a:b", "a/b", " ", "trailing ", "a\\b"] {
        XCTAssertFalse(OCNoteExport.VaultDestination.supports(name))
      }
    }

    func testVaultDestinationRequiresAnonymousInputExactLengthAndExclusivePublication() throws {
      let folder = try fixtureDirectory()
      defer { try? FileManager.default.removeItem(at: folder) }
      let provider = fixtureProvider()
      let destination = try OCNoteExport.VaultDestination(
        folder: folder, name: "Photo.bin", provider: provider)
      let input = folder.appendingPathComponent("input")
      let data = Data((0..<142_873).map { UInt8(truncatingIfNeeded: $0) })
      try data.write(to: input)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
      let reader = try FileHandle(forReadingFrom: input)
      defer { try? reader.close() }
      let length = Int64(data.count)
      XCTAssertThrowsError(
        try destination.save(reader, length: length, provider: provider, check: {}))
      try FileManager.default.removeItem(at: input)
      XCTAssertThrowsError(
        try destination.save(reader, length: length - 1, provider: provider, check: {}))
      let outside = try fixtureDirectory()
      defer { try? FileManager.default.removeItem(at: outside) }
      XCTAssertThrowsError(
        try destination.save(
          reader, length: length, provider: fixtureProvider(replacement: outside), check: {}))
      XCTAssertTrue(try names(in: outside).isEmpty)
      XCTAssertThrowsError(
        try destination.save(
          reader, length: length, provider: provider,
          check: {
            if let name = try FileManager.default.contentsOfDirectory(atPath: folder.path).first,
              let size = try FileManager.default.attributesOfItem(
                atPath: folder.appendingPathComponent(name).path)[.size] as? NSNumber,
              size.intValue > 0
            {
              throw CancellationError()
            }
          }))
      XCTAssertTrue(try names(in: folder).isEmpty)
      try destination.save(reader, length: length, provider: provider, check: {})
      XCTAssertThrowsError(
        try destination.save(reader, length: length, provider: provider, check: {})
      ) {
        XCTAssertEqual($0 as? OCNoteExportError, .destinationExists)
      }
      XCTAssertEqual(try names(in: folder), ["Photo.bin"])
      XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Photo.bin")), data)
    }
  #endif

  private func fixtureDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  private func fixtureProvider(replacement: URL? = nil) -> OCNoteExport.Provider {
    OCNoteExport.Provider(
      startAccess: { _ in true }, stopAccess: { _ in },
      coordinate: { url, access in
        access(replacement ?? url)
        return true
      })
  }

  private func names(in folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
  }

  private func save(
    _ name: String, to folder: URL, provider: OCNoteExport.Provider,
    requireCurrent: @escaping @Sendable () throws -> Void = {}
  ) throws -> String {
    try OCNoteExport.saveSelection(
      bytes: bytes, basename: name, selection: [folder], provider: provider,
      requireCurrent: requireCurrent)
  }
}

private final class ExportScopeFixture: Sendable {
  let revoked = Mutex(false)
  let access = Mutex<[URL]>([])

  func started(_ url: URL) -> Bool {
    access.withLock { $0.append(url) }
    return true
  }

  func finished(_ url: URL) {
    access.withLock { $0.append(url) }
  }
}
