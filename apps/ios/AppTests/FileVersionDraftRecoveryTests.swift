import Foundation
import XCTest

@testable import Raiun
@testable import RaiunCore

@MainActor
final class FileVersionDraftRecoveryTests: XCTestCase {
  func testHistoricalDraftEligibilityUsesHistoricalSizeAndStrongTag() async throws {
    let version = RemoteFileVersion(id: "revision", modifiedAt: nil, size: 19, etag: "\"old\"")
    for name in ["Plan.txt", "Plan.TXT", "Plan.md", "Plan.Markdown"] {
      let item = file(name, size: Int64(TextEditorDocument.maximumBytes) + 1)
      XCTAssertTrue(FileVersionDraftRecovery.eligible(version, item: item))
    }
    for name in ["Plan.pdf", "Plan.ocnote", "Plan.json", "README"] {
      XCTAssertFalse(FileVersionDraftRecovery.eligible(version, item: file(name)))
    }
    XCTAssertFalse(
      FileVersionDraftRecovery.eligible(version, item: file("Plan.txt", encrypted: true)))
    for record in [
      RemoteFileVersion(id: "revision", modifiedAt: nil, size: 19, etag: "W/\"old\""),
      RemoteFileVersion(id: "revision", modifiedAt: nil, size: nil, etag: "\"old\""),
      RemoteFileVersion(
        id: "revision", modifiedAt: nil,
        size: Int64(TextEditorDocument.maximumBytes) + 1, etag: "\"old\""),
    ] {
      XCTAssertFalse(FileVersionDraftRecovery.eligible(record, item: file("Plan.txt")))
    }
  }

  func testDraftNamesDifferFromSourceAndFallBackForUnsafeStem() async throws {
    XCTAssertEqual(
      try FileVersionDraftRecovery.basename(
        original: "Project.Markdown", kind: .markdown, label: "Recovered version"),
      "Project (Recovered version)")
    XCTAssertEqual(
      try FileVersionDraftRecovery.basename(
        original: "Project.v2.txt", kind: .plainText, label: "Recovered version"),
      "Recovered version")
    XCTAssertEqual(
      try FileVersionDraftRecovery.basename(
        original: "Recovered version.TXT", kind: .plainText, label: "Recovered version"),
      "Recovered version (Recovered version)")
  }

  func testRecoveredMarkdownCreatesAnIndependentDraftAndKeepsOriginalBytes() async throws {
    let library = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: library) }
    let server = URL(string: "https://cloud.example.test")!
    let account = CloudAccount(id: UUID().uuidString, server: server, displayName: "Synthetic")
    let root = server.appendingPathComponent("dav/spaces/synthetic")
    let space = CloudSpace(id: "space", name: "Personal", davRoot: root, rootItemID: "root")
    let origin = try NewTextDraftOrigin(
      account: account, space: space, folderID: space.rootItemID, folderURL: root,
      folderName: "Personal")
    let disk = NewTextDraftStore(library: library)
    let current = Data("# Current".utf8)
    let original = try disk.create(
      account: account, origin: origin, basename: "Plan", body: current, kind: .markdown)
    let historical = Data([0xef, 0xbb, 0xbf]) + Data("# Past\r\n".utf8)
    let item = file("Plan.Markdown", size: Int64(historical.count))
    let version = try TextEditorDocument(item: item, bytes: historical, verifiedETag: "\"current\"")
    let basename = try FileVersionDraftRecovery.basename(
      original: item.name, kind: .markdown, label: "Recovered version")
    let saved = try disk.create(
      account: account, origin: origin, basename: basename, body: version.encodedBytes,
      kind: .markdown)
    XCTAssertNotEqual(saved.summary.id, original.summary.id)
    XCTAssertEqual(saved.summary.filename, "Plan (Recovered version).md")
    XCTAssertEqual(
      try disk.load(saved.summary.id, account: account, kind: .markdown)?.body, historical)
    XCTAssertEqual(
      try disk.load(original.summary.id, account: account, kind: .markdown)?.body, current)
  }

  private func file(_ name: String, size: Int64 = 19, encrypted: Bool = false) -> CloudItem {
    CloudItem(
      id: "file", name: name,
      url: URL(string: "https://cloud.example.test/dav/space")!
        .appendingPathComponent(name), isFolder: false, size: size, modifiedAt: nil,
      etag: "\"current\"", isEncryptedBoundary: encrypted)
  }
}
