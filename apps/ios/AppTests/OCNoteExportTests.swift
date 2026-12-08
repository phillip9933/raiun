import Darwin
import Foundation
import Synchronization
import XCTest

@testable import Raiun

final class OCNoteExportTests: XCTestCase {
  private let bytes = Data("{\"type\":\"doc\",\"content\":[]}\r\n".utf8)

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
