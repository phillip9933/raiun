import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class GalleryCatalogTests: XCTestCase {
  private let accountID = "gallery-account"
  private let server = URL(string: "https://gallery.example.test")!

  func testCatalogFilesAreSeparateBoundedAndRemovedWithOneAccount() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = GalleryCatalogFile(
      preferences: GalleryPreferences.url(directory: dir, accountID: accountID))
    let b = GalleryCatalogFile(
      preferences: GalleryPreferences.url(directory: dir, accountID: "other"))
    let source = fixture()
    let data = try source.catalog.snapshot(
      accountID: accountID, server: server, spaces: [source.space])
    try a.save(data)
    try b.save(Data([1]))
    XCTAssertEqual(try a.read(), data)
    XCTAssertThrowsError(try a.save(Data(count: GalleryListings.maximumSnapshotBytes + 1)))
    XCTAssertEqual(try a.read(), data)
    try a.remove()
    try a.remove()
    XCTAssertThrowsError(try a.read())
    XCTAssertEqual(try b.read(), Data([1]))
  }

  func testFileChecksOnlyUseCachedVisibleOrdinaryDescendantsOfCurrentFolder() {
    let source = fixture()
    var catalog = source.catalog
    let selection = source.album
    let text = item("summary.txt", in: source.nested.url, type: "text/plain")
    catalog.record(
      space: source.space, folder: source.nested.url, folderID: source.nested.id,
      items: [source.video, text, item(".hidden.txt", in: source.nested.url, type: "text/plain")])
    func names(hidden: Bool, folderID: String) -> Set<String> {
      Set(
        catalog.cachedDescendantFiles(
          in: source.space, below: selection.url, folderID: folderID, showHidden: hidden
        ).map(\.name))
    }
    XCTAssertEqual(
      names(hidden: false, folderID: selection.id), ["summary.txt", source.video.name])
    XCTAssertEqual(
      names(hidden: true, folderID: selection.id),
      ["summary.txt", source.video.name, ".hidden.txt"])
    XCTAssertTrue(names(hidden: true, folderID: "replacement").isEmpty)
    let before = catalog.revision
    catalog.record(
      space: source.space, folder: selection.url, folderID: selection.id,
      items: [source.still])
    XCTAssertNotEqual(catalog.revision, before)
    XCTAssertTrue(names(hidden: true, folderID: selection.id).isEmpty)
  }

  func testSnapshotKeepsOrdinaryMediaAndRequiredAncestorsOnly() throws {
    let source = fixture()
    let bytes = try source.catalog.snapshot(
      accountID: accountID, server: server, spaces: [source.space])
    let json = try XCTUnwrap(String(data: bytes, encoding: .utf8))
    for name in [source.album.name, source.nested.name, source.still.name, source.video.name] {
      XCTAssertTrue(json.contains(name), name)
    }
    for privateValue in [
      "private-report.txt", "unrelated-empty-folder", "sealed.vault", "sealed-media.jpg",
      "boundary-folder", "boundary-media.jpg", "synthetic-permission-secret", source.space.name,
    ] {
      XCTAssertFalse(json.contains(privateValue), privateValue)
    }

    let currentSpace = space(label: "Current Space label")
    let restored = try restore(bytes, spaces: [currentSpace])
    let photos = restored.photos(
      spaces: [currentSpace], source: .all, display: .init(), includeVideos: false)
    let still = try XCTUnwrap(photos.first)
    XCTAssertEqual(photos.map(\.item.name), [source.still.name])
    XCTAssertEqual(still.folderID, source.album.id)
    XCTAssertEqual(still.space.name, currentSpace.name)
    XCTAssertEqual(still.item.id, source.still.id)
    XCTAssertEqual(still.item.size, source.still.size)
    XCTAssertEqual(still.item.etag, source.still.etag)
    XCTAssertEqual(still.item.modifiedAt, source.still.modifiedAt)
    XCTAssertEqual(still.item.listedFileType, .image)
    XCTAssertNil(still.item.permissions)
    XCTAssertNil(still.item.listedCreationDate)

    let scoped = restored.photos(
      spaces: [currentSpace], source: .current(currentSpace, source.album.url),
      display: .init(showHidden: true), includeVideos: true)
    XCTAssertEqual(
      Set(scoped.map(\.item.name)), [source.still.name, source.video.name, ".hidden.jpg"])
    XCTAssertEqual(scoped.first { $0.item.id == source.video.id }?.item.listedFileType, .video)
    let videos = restored.photos(
      spaces: [currentSpace], source: .all, display: .init(), includeVideos: true)
    XCTAssertEqual(Set(videos.map(\.item.name)), [source.still.name, source.video.name])
  }

  func testRestoreRejectsWrongSignInMalformedAndOversizedRecords() throws {
    let source = fixture()
    let bytes = try source.catalog.snapshot(
      accountID: accountID, server: server, spaces: [source.space])
    XCTAssertThrowsError(
      try GalleryListings.restore(
        bytes, accountID: "another-account", server: server, spaces: [source.space]))
    XCTAssertThrowsError(
      try GalleryListings.restore(
        bytes, accountID: accountID, server: URL(string: "https://other.example.test")!,
        spaces: [source.space]))
    for malformed in [Data(), Data("{\"version\": 1}".utf8), Data(bytes.dropLast())] {
      XCTAssertThrowsError(try restore(malformed, spaces: [source.space]))
    }

    // Keep the underlying JSON valid so this checks the byte limit independently of parsing.
    XCTAssertNoThrow(try restore(bytes + Data([0x20]), spaces: [source.space]))
    var oversized = bytes
    oversized.append(Data(repeating: 0x20, count: (4 * 1_024 * 1_024) - bytes.count + 1))
    XCTAssertThrowsError(try restore(oversized, spaces: [source.space]))
  }

  func testRestoredCatalogRequiresCurrentSpaceSignatureAndDiscardsReplacedAncestors() throws {
    let source = fixture()
    let bytes = try source.catalog.snapshot(
      accountID: accountID, server: server, spaces: [source.space])
    let variants = [
      [], [space(id: "replacement-space")], [space(path: "other-root")],
      [space(rootID: "replacement-root")], [space(personal: false)],
    ]
    for available in variants {
      let restored = try restore(bytes, spaces: available)
      XCTAssertTrue(
        restored.photos(
          spaces: [source.space], source: .all, display: .init(showHidden: true),
          includeVideos: true
        ).isEmpty)
    }

    var restored = try restore(bytes, spaces: [source.space])
    let replacement = item(
      source.album.name, in: source.space.davRoot, id: "new-album", folder: true)
    restored.record(
      space: source.space, folder: source.space.davRoot, folderID: source.space.rootItemID,
      items: [replacement])
    restored.record(
      space: source.space, folder: source.album.url, folderID: source.album.id,
      items: [source.still])
    XCTAssertTrue(
      restored.photos(
        spaces: [source.space], source: .all, display: .init(showHidden: true), includeVideos: true
      ).isEmpty)
  }

  func testRestoredExactVersionsStillRequireFreshPageProof() throws {
    let source = fixture()
    let bytes = try source.catalog.snapshot(
      accountID: accountID, server: server, spaces: [source.space])
    let restored = try restore(bytes, spaces: [source.space])
    let rows = restored.photos(
      spaces: [source.space], source: .all, display: .init(), includeVideos: false)
    let row = try XCTUnwrap(rows.first)
    var page = GalleryPageCheck()
    XCTAssertEqual(page.pending(in: rows).map(\.id), [row.id])
    XCTAssertTrue(page.verified(in: rows).isEmpty)
    let changed = item(
      source.still.name, in: source.album.url, id: source.still.id, etag: "\"new\"")
    page.record(row, children: [changed])
    XCTAssertTrue(page.verified(in: rows).isEmpty)
    page.record(row, children: [source.still])
    XCTAssertEqual(page.verified(in: rows).map(\.id), [row.id])
  }

  private func restore(_ bytes: Data, spaces: [CloudSpace]) throws -> GalleryListings {
    try GalleryListings.restore(bytes, accountID: accountID, server: server, spaces: spaces)
  }

  private func space(
    id: String = "personal-space", label: String = "Unpersisted display label",
    path: String = "personal-root", rootID: String = "root-item", personal: Bool = true
  ) -> CloudSpace {
    CloudSpace(
      id: id, name: label, davRoot: server.appendingPathComponent("dav/\(path)", isDirectory: true),
      rootItemID: rootID, isProject: !personal, isPersonal: personal)
  }

  private func item(
    _ name: String, in parent: URL, id: String? = nil, etag: String = "\"etag-1\"",
    type: String = "image/jpeg", folder: Bool = false, encrypted: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: id ?? name, name: name, url: parent.appendingPathComponent(name, isDirectory: folder),
      isFolder: folder, size: folder ? nil : 10,
      modifiedAt: Date(timeIntervalSince1970: 1_800_000_000),
      etag: etag, permissions: "synthetic-permission-secret", isEncryptedBoundary: encrypted,
      listedContentType: folder ? nil : type, listedCreationDate: Date(timeIntervalSince1970: 10))
  }

  private func fixture() -> (
    catalog: GalleryListings, space: CloudSpace, album: CloudItem, nested: CloudItem,
    still: CloudItem, video: CloudItem
  ) {
    let space = space()
    let album = item("ordinary-album", in: space.davRoot, folder: true)
    let nested = item("ordinary-descendant", in: album.url, folder: true)
    let still = item("photo.jpg", in: album.url)
    let video = item("clip.mp4", in: nested.url, type: "video/mp4")
    let vault = item("sealed.vault", in: space.davRoot, folder: true)
    let boundary = item("boundary-folder", in: space.davRoot, folder: true, encrypted: true)
    var catalog = GalleryListings()
    catalog.record(
      space: space, folder: space.davRoot, folderID: space.rootItemID,
      items: [
        album, item("private-report.txt", in: space.davRoot, type: "text/plain"),
        item("unrelated-empty-folder", in: space.davRoot, folder: true), vault, boundary,
      ])
    catalog.record(
      space: space, folder: vault.url, folderID: vault.id,
      items: [
        item("sealed-media.jpg", in: vault.url)
      ])
    catalog.record(
      space: space, folder: boundary.url, folderID: boundary.id,
      items: [
        item("boundary-media.jpg", in: boundary.url)
      ])
    catalog.record(space: space, folder: album.url, folderID: album.id, items: [still, nested])
    catalog.record(
      space: space, folder: nested.url, folderID: nested.id,
      items: [
        video, item(".hidden.jpg", in: nested.url),
      ])
    return (catalog, space, album, nested, still, video)
  }
}
