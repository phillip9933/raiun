import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class FolderPhotoTimelineTests: XCTestCase {
  func testKnownDaysAndPhotosAreNewestFirstWithBadDatesLast() {
    let early = instant("2026-12-12T02:00:00Z")
    let newest = instant("2026-12-12T18:12:00Z")
    let older = instant("2026-12-11T18:12:00Z")
    let items = [
      photo("unknown.jpg"), photo("early.jpg", modified: early),
      photo("older.jpg", modified: older), photo("new.jpg", modified: newest),
      photo("same-date.jpg", modified: newest),
      photo("unix-zero.jpg", modified: Date(timeIntervalSince1970: 0)),
      photo("negative.jpg", modified: Date(timeIntervalSince1970: -1)),
      photo("infinite.jpg", modified: Date(timeIntervalSince1970: .infinity)),
    ]
    let groups = grouped(items)
    XCTAssertEqual(
      groups.map(\.date), [instant("2026-12-12T00:00:00Z"), instant("2026-12-11T00:00:00Z"), nil])
    XCTAssertEqual(
      names(groups),
      [
        ["new.jpg", "same-date.jpg", "early.jpg"], ["older.jpg"],
        ["unknown.jpg", "unix-zero.jpg", "negative.jpg", "infinite.jpg"],
      ])
  }

  func testGroupingUsesTheLocalDayRatherThanUTCOrCaptureDate() {
    let before = photo(
      "before.jpg", modified: instant("2026-12-11T23:55:00Z"),
      created: instant("2026-12-10T12:00:00Z"))
    let after = photo(
      "after.jpg", modified: instant("2026-12-12T00:05:00Z"),
      created: instant("2026-12-13T12:00:00Z"))
    XCTAssertEqual(names(grouped([before, after])), [["after.jpg"], ["before.jpg"]])
    let tokyo = grouped([before, after], zone: "Asia/Tokyo")
    XCTAssertEqual(names(tokyo), [["after.jpg", "before.jpg"]])
    XCTAssertEqual(tokyo.first?.date, instant("2026-12-11T15:00:00Z"))
    let california = grouped([before, after], zone: "America/Los_Angeles")
    XCTAssertEqual(names(california), [["after.jpg", "before.jpg"]])
    XCTAssertEqual(california.first?.date, instant("2026-12-11T08:00:00Z"))
  }

  func testScopeDoesNotExposeEncryptedFoldersVideosOrUnclassifiedItems() {
    let candidates = [
      photo("not-a-photo.jpg", mediaType: "video/mp4"),
      photo("no-reported-type.jpg", mediaType: nil),
      photo("malformed-type.jpg", mediaType: ";image/jpeg"),
      photo("folder", directory: true), photo("encrypted.jpg", encrypted: true),
      photo("nested.jpg", parent: "example%2EVaUlT"),
      photo("encrypted.VAULT", pathName: "photo.jpg"),
      photo(".hidden.jpg"), photo("listed-no-suffix", mediaType: " Image/JPEG; charset=utf-8 "),
    ]
    XCTAssertEqual(names(grouped(candidates)), [["listed-no-suffix"]])
    XCTAssertEqual(
      names(grouped(candidates, display: BrowserFileDisplay(showHidden: true))),
      [[".hidden.jpg", "listed-no-suffix"]])
    XCTAssertTrue(grouped(Array(candidates.dropLast(2))).isEmpty)
  }

  func testMediaTimelineAddsOnlyVisibleOrdinaryVideosInDateOrder() {
    let movie = photo(
      "recording", modified: instant("2026-12-12T14:00:00Z"), mediaType: " ViDeO/MP4; codecs=avc1 ")
    let still = photo("still.jpg", modified: instant("2026-12-12T08:00:00Z"))
    let candidates = [
      still, movie, photo(".hidden.mp4", mediaType: "video/mp4"),
      photo("encrypted.mp4", mediaType: "video/mp4", encrypted: true),
      photo("nested.mp4", mediaType: "video/mp4", parent: "example.vault"),
      photo("folder", mediaType: "video/mp4", directory: true),
      photo("audio.mp4", mediaType: "audio/mp4"), photo("unclassified.mp4", mediaType: nil),
      photo("malformed.mp4", mediaType: ";video/mp4"),
    ]
    XCTAssertTrue(FolderPhotoTimelineDay.isVideo(movie))
    XCTAssertFalse(FolderPhotoTimelineDay.isVideo(still))
    XCTAssertEqual(names(grouped(candidates)), [["still.jpg"]])
    XCTAssertEqual(names(grouped(candidates, includeVideos: true)), [["recording", "still.jpg"]])
    XCTAssertEqual(
      names(
        grouped(candidates, display: BrowserFileDisplay(showHidden: true), includeVideos: true)),
      [["recording", "still.jpg"], [".hidden.mp4"]])
  }

  private func grouped(
    _ items: [CloudItem], zone: String = "UTC", display: BrowserFileDisplay = BrowserFileDisplay(),
    includeVideos: Bool = false
  ) -> [FolderPhotoTimelineDay] {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return FolderPhotoTimelineDay.grouped(
      items, display: display, calendar: calendar, includeVideos: includeVideos)
  }

  private func names(_ days: [FolderPhotoTimelineDay]) -> [[String]] {
    days.map { $0.photos.map(\.item.name) }
  }

  private func instant(_ text: String) -> Date {
    ISO8601DateFormatter().date(from: text)!
  }

  private func photo(
    _ name: String, modified: Date? = nil, created: Date? = nil, mediaType: String? = "image/jpeg",
    parent: String = "folder", pathName: String? = nil, directory: Bool = false,
    encrypted: Bool = false
  ) -> CloudItem {
    let parent = URL(string: "https://example.invalid/dav/spaces/box/\(parent)/")!
    return CloudItem(
      id: name, name: name,
      url: parent.appendingPathComponent(pathName ?? name, isDirectory: directory),
      isFolder: directory, size: nil, modifiedAt: modified, etag: nil,
      isEncryptedBoundary: encrypted, listedContentType: mediaType, listedCreationDate: created)
  }
}

extension FolderPhotoTimelineTests {
  func testGalleryUsesSelectedSpacesAndCurrentBrowsedSubtree() {
    let personal = gallerySpace("personal")
    let project = gallerySpace("project", personal: false)
    let folder = galleryItem("album", in: personal.davRoot, directory: true)
    let child = galleryItem("nested", in: folder.url, directory: true)
    var index = GalleryListings()
    index.record(
      space: personal, folder: personal.davRoot, folderID: personal.rootItemID,
      items: [galleryItem("root.jpg", in: personal.davRoot), folder])
    index.record(
      space: personal, folder: folder.url, folderID: folder.id,
      items: [galleryItem("still.jpg", in: folder.url), child])
    index.record(
      space: personal, folder: child.url, folderID: child.id,
      items: [galleryItem("clip.mp4", in: child.url, mediaType: "video/mp4")])
    index.record(
      space: project, folder: project.davRoot, folderID: project.rootItemID,
      items: [galleryItem("root.jpg", in: project.davRoot)])
    let spaces = [personal, project]
    let all = index.photos(
      spaces: spaces, source: .all, display: BrowserFileDisplay(), includeVideos: true)
    XCTAssertEqual(all.map(\.item.name), ["root.jpg", "still.jpg", "clip.mp4", "root.jpg"])
    XCTAssertEqual(Set(all.map(\.id)).count, 4)
    let current = index.photos(
      spaces: spaces, source: .current(personal, folder.url), display: BrowserFileDisplay(),
      includeVideos: false)
    XCTAssertEqual(current.map(\.item.name), ["still.jpg"])
    XCTAssertEqual(current.first?.id, all.dropFirst().first?.id)
    XCTAssertEqual(names(index, spaces, source: .selected([Data(project.id.utf8)])), ["root.jpg"])
    XCTAssertTrue(names(index, spaces, source: .selected([])).isEmpty)
    XCTAssertTrue(names(index, [project], source: .current(personal, folder.url)).isEmpty)
  }

  func testGalleryHidesVaultsAndHonorsHiddenAncestors() {
    let space = gallerySpace("personal")
    let hidden = galleryItem(".album", in: space.davRoot, directory: true)
    let vault = galleryItem("Secret.VaUlT", in: space.davRoot, directory: true)
    let encrypted = galleryItem("encrypted", in: space.davRoot, directory: true, encrypted: true)
    var index = GalleryListings()
    index.record(
      space: space, folder: space.davRoot, folderID: space.rootItemID,
      items: [hidden, vault, encrypted, galleryItem(".hidden.jpg", in: space.davRoot)])
    for folder in [hidden, vault, encrypted] {
      index.record(
        space: space, folder: folder.url, folderID: folder.id,
        items: [galleryItem("inside.jpg", in: folder.url)])
    }
    XCTAssertTrue(names(index, [space]).isEmpty)
    let shown = index.photos(
      spaces: [space], source: .all, display: BrowserFileDisplay(showHidden: true),
      includeVideos: true)
    XCTAssertEqual(shown.map(\.folderID), [space.rootItemID, hidden.id])
  }

  func testGalleryRejectsAliasesAndMissingOrReplacedBranches() {
    let space = gallerySpace("personal")
    let folder = galleryItem("album", in: space.davRoot, directory: true)
    let deep = galleryItem("deep", in: folder.url, directory: true)
    let alias = galleryItem("alias", in: deep.url, id: folder.id, directory: true)
    let photo = galleryItem("photo.jpg", in: deep.url)
    var index = GalleryListings()
    index.record(space: space, folder: deep.url, folderID: deep.id, items: [photo])
    XCTAssertTrue(names(index, [space]).isEmpty)
    index.record(space: space, folder: space.davRoot, folderID: space.rootItemID, items: [folder])
    index.record(space: space, folder: folder.url, folderID: folder.id, items: [deep])
    XCTAssertTrue(names(index, [space]).isEmpty)
    index.record(space: space, folder: deep.url, folderID: deep.id, items: [photo])
    XCTAssertEqual(names(index, [space]), ["photo.jpg"])

    index.record(space: space, folder: deep.url, folderID: deep.id, items: [photo, alias])
    XCTAssertTrue(names(index, [space]).isEmpty)
    index.record(space: space, folder: deep.url, folderID: deep.id, items: [photo])
    XCTAssertEqual(names(index, [space]), ["photo.jpg"])
    let replacement = galleryItem(folder.name, in: space.davRoot, id: "new", directory: true)
    index.record(
      space: space, folder: space.davRoot, folderID: space.rootItemID, items: [replacement])
    index.record(space: space, folder: space.davRoot, folderID: space.rootItemID, items: [folder])
    index.record(space: space, folder: folder.url, folderID: folder.id, items: [deep])
    XCTAssertTrue(names(index, [space]).isEmpty)

    index.record(space: space, folder: deep.url, folderID: deep.id, items: [photo])
    index.evict(space: space, folder: folder.url)
    index.record(space: space, folder: folder.url, folderID: folder.id, items: [deep])
    XCTAssertTrue(names(index, [space]).isEmpty)
  }

  func testGalleryRejectsWrongParentUncertainSpaceAndDuplicateItems() {
    let space = gallerySpace("personal")
    let alias = CloudSpace(
      id: "alias", name: "Alias", davRoot: space.davRoot, rootItemID: "alias-root", isPersonal: true
    )
    let untyped = CloudSpace(
      id: space.id, name: space.name, davRoot: space.davRoot, rootItemID: space.rootItemID)
    let photo = galleryItem("still.jpg", in: space.davRoot)
    let sibling = galleryItem("wrong.jpg", in: gallerySpace("other").davRoot)
    var index = GalleryListings()
    index.record(space: space, folder: space.davRoot, folderID: space.rootItemID, items: [photo])
    XCTAssertTrue(names(index, [space, alias]).isEmpty)
    XCTAssertTrue(names(index, [space, untyped]).isEmpty)
    XCTAssertTrue(names(index, [untyped]).isEmpty)
    index.record(
      space: space, folder: space.davRoot, folderID: space.rootItemID, items: [photo, sibling])
    XCTAssertTrue(names(index, [space]).isEmpty)
    index.record(
      space: space, folder: space.davRoot, folderID: space.rootItemID, items: [photo, photo])
    XCTAssertTrue(names(index, [space]).isEmpty)
  }

  func testGalleryKeepsFolderAndListingRowsBounded() {
    let space = gallerySpace("personal")
    let folders = (0..<65).map { galleryItem("folder-\($0)", in: space.davRoot, directory: true) }
    var index = GalleryListings()
    index.record(space: space, folder: space.davRoot, folderID: space.rootItemID, items: folders)
    for folder in folders {
      index.record(
        space: space, folder: folder.url, folderID: folder.id,
        items: [galleryItem("\(folder.name).jpg", in: folder.url)])
    }
    let retained = names(index, [space])
    XCTAssertEqual(retained.count, 63)
    XCTAssertEqual(retained.first, "folder-2.jpg")
    let oversize = (0..<4_097).map { galleryItem("\($0).jpg", in: space.davRoot) }
    index.record(space: space, folder: space.davRoot, folderID: space.rootItemID, items: oversize)
    XCTAssertTrue(names(index, [space]).isEmpty)
  }

  func testGalleryStableOrderingIgnoresListingOrderWhenDatesTie() {
    let a = gallerySpace("a")
    let z = gallerySpace("z", personal: false)
    func row(_ space: CloudSpace, _ name: String) -> GalleryListingPhoto {
      .init(
        space: space, folder: space.davRoot, folderID: space.rootItemID,
        item: galleryItem(name, in: space.davRoot))
    }
    let rows = [row(z, "a.jpg"), row(a, "c.jpg"), row(a, "b.jpg")]
    let ordered = rows.sorted(by: GalleryListingPhoto.precedes)
    XCTAssertEqual(ordered.map(\.item.name), ["b.jpg", "c.jpg", "a.jpg"])
    XCTAssertEqual(
      rows.reversed().sorted(by: GalleryListingPhoto.precedes).map(\.id), ordered.map(\.id))
  }

  func testGalleryGroupsCameraDaysWithoutShiftingLocalDatesAndLabelsUnknownLast() throws {
    let zone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    let taken = try XCTUnwrap(GalleryDay.cameraDate("2024:02:29 00:01:02", in: zone))
    XCTAssertEqual(taken, instant("2024-02-29T08:00:00Z"))
    XCTAssertEqual(GalleryDay.videoDate(instant("2024-02-29T00:01:02Z"), in: zone), taken)
    for bad in ["2023:02:29 12:00:00", "2024:02:29 24:00:00", "2024:02:29", "0000:02:01 10:00:00"] {
      XCTAssertNil(GalleryDay.cameraDate(bad, in: zone))
    }
    let space = gallerySpace("personal")
    func row(_ name: String, modified: Date? = nil) -> GalleryListingPhoto {
      GalleryListingPhoto(
        space: space, folder: space.davRoot, folderID: space.rootItemID,
        item: photo(name, modified: modified))
    }
    let rows = [
      row("unknown.jpg"), row("local.jpg", modified: instant("2026-10-01T10:01:00Z")),
      row("cloud.jpg", modified: instant("2024-03-02T02:01:00Z")),
    ]
    let grouped = GalleryDay.grouped(rows, calendar: calendar) {
      $0.item.name == "local.jpg" ? taken : nil
    }
    XCTAssertEqual(grouped.map(\.date), [instant("2024-03-01T08:00:00Z"), taken, nil])
    XCTAssertEqual(
      grouped.flatMap { $0.photos.map(\.item.name) }, ["cloud.jpg", "local.jpg", "unknown.jpg"])
  }

  func testGalleryOrdersCaptureDaysBeforePagingAndDropsReplacedDates() throws {
    XCTAssertTrue(FolderPhotoTimelineDay.isJPEG(photo("image", mediaType: " IMAGE/JPEG; q=1")))
    XCTAssertFalse(FolderPhotoTimelineDay.isJPEG(photo("image.jpg", mediaType: "image/png")))
    XCTAssertFalse(FolderPhotoTimelineDay.isJPEG(photo("image.jpg", mediaType: nil)))
    let space = gallerySpace("personal")
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    func row(_ number: Int, tag: String = "\"v1\"") -> GalleryListingPhoto {
      let name = "image-\(number).jpg"
      let item = CloudItem(
        id: String(number), name: name, url: space.davRoot.appendingPathComponent(name),
        isFolder: false, size: 256,
        modifiedAt: Date(timeIntervalSince1970: 1_709_250_600 - Double(number)), etag: tag,
        listedContentType: "image/jpeg")
      return GalleryListingPhoto(
        space: space, folder: space.davRoot, folderID: space.rootItemID, item: item)
    }
    let photos = (1...141).map { row($0) }
    var order = GalleryOrder()
    order.record(GalleryDay.cameraDate("2026:04:15 23:45:30", in: .gmt), for: row(141))
    order.record(nil, for: row(1))
    XCTAssertFalse(order.needsDate(row(1)))
    for size in [12, 128] {
      let ids = stride(from: 0, to: photos.count, by: size).flatMap { offset in
        order.window(photos.reversed(), calendar: calendar, offset: offset, limit: size)
          .map(\.item.id)
      }
      XCTAssertEqual(ids, ["141"] + (1...140).map(String.init))
    }
    let replacement = row(141, tag: "\"v2\"")
    XCTAssertTrue(order.needsDate(replacement))
    XCTAssertNil(order.date(for: replacement))
    let fresh = Array(photos.dropLast()) + [replacement]
    order.retain(fresh)
    XCTAssertTrue(order.needsDate(row(141)))
    XCTAssertEqual(order.window(fresh, calendar: calendar, offset: 0, limit: 1).first?.item.id, "1")
    XCTAssertTrue(order.window(fresh, calendar: calendar, offset: 141, limit: 12).isEmpty)
  }

  func testDeniedGalleryFolderFreesTheWindowAndRequiresFreshProofForReplacementRows() throws {
    let first = gallerySpace("a")
    let other = gallerySpace("b", personal: false)
    let album = galleryItem("album", in: first.davRoot, directory: true)
    let nested = galleryItem("child", in: album.url, directory: true)
    let items = (0..<12).map { galleryItem("still-\($0).jpg", in: album.url) }
    let next = CloudItem(
      id: "available", name: "available.jpg",
      url: other.davRoot.appendingPathComponent("available.jpg"),
      isFolder: false, size: 21, modifiedAt: nil, etag: "\"v1\"", listedContentType: "image/jpeg")
    var catalog = GalleryListings()
    catalog.record(space: first, folder: first.davRoot, folderID: first.rootItemID, items: [album])
    catalog.record(space: first, folder: album.url, folderID: album.id, items: items + [nested])
    catalog.record(
      space: first, folder: nested.url, folderID: nested.id,
      items: [galleryItem("deep.jpg", in: nested.url)])
    catalog.record(space: other, folder: other.davRoot, folderID: other.rootItemID, items: [next])
    func window(_ denied: GalleryUnavailableFolders) -> [GalleryListingPhoto] {
      let all = denied.applying(to: catalog).photos(
        spaces: [first, other], source: .all, display: .init(), includeVideos: false)
      return GalleryOrder().window(all, calendar: .current, offset: 0, limit: 12)
    }
    let original = window(.init())
    XCTAssertEqual(original.count, 12)
    let parent = try XCTUnwrap(original.first { $0.folderID == album.id })
    for status in [403, 404, 410] {
      var denied = GalleryUnavailableFolders()
      denied.record(parent, error: CloudError.http(status))
      let visible = window(denied)
      XCTAssertEqual(visible.map(\.item.id), [next.id])
      var proof = GalleryPageCheck()
      XCTAssertTrue(proof.verified(in: visible).isEmpty)
      proof.record(try XCTUnwrap(visible.first), children: [next])
      XCTAssertEqual(proof.verified(in: visible).map(\.item.id), [next.id])
    }
    var retry = GalleryUnavailableFolders()
    for failure in [CloudError.http(401), .http(503), .network, .invalidResponse] {
      retry.record(parent, error: failure)
    }
    retry.record(parent, error: CancellationError())
    XCTAssertTrue(retry.isEmpty)
    XCTAssertEqual(window(retry).map(\.id), original.map(\.id))
  }

  func testRefreshReplacesOldVersionAndChecksNewlyVisibleParentsOnlyOnce() throws {
    let space = gallerySpace("personal")
    let project = gallerySpace("project", personal: false)
    func photo(_ name: String, in space: CloudSpace, version: String) -> CloudItem {
      CloudItem(
        id: name, name: name, url: space.davRoot.appendingPathComponent(name),
        isFolder: false, size: 20, modifiedAt: nil, etag: "\"\(version)\"",
        listedContentType: "image/jpeg")
    }
    let stale = photo("still.jpg", in: space, version: "1")
    let gone = photo("gone.jpg", in: space, version: "1")
    let other = photo("still.jpg", in: project, version: "1")
    var index = GalleryListings()
    func photos() -> [GalleryListingPhoto] {
      index.photos(spaces: [space, project], source: .all, display: .init(), includeVideos: false)
    }
    index.record(
      space: space, folder: space.davRoot, folderID: space.rootItemID, items: [stale, gone])
    index.record(
      space: project, folder: project.davRoot, folderID: project.rootItemID, items: [other])
    var check = GalleryPageCheck()
    let before = Array(photos().prefix(2))
    XCTAssertEqual(check.pending(in: before).count, 1)
    let new = [
      photo("still.jpg", in: space, version: "2"), photo("new.jpg", in: space, version: "1"),
    ]
    check.record(try XCTUnwrap(before.first), children: new)
    index.record(space: space, folder: space.davRoot, folderID: space.rootItemID, items: new)
    XCTAssertTrue(check.verified(in: before).isEmpty)
    XCTAssertEqual(check.verified(in: photos()).map(\.item.name), ["still.jpg", "new.jpg"])
    XCTAssertEqual(check.verified(in: photos()).first?.item.etag, "\"2\"")
    let pending = check.pending(in: photos())
    XCTAssertEqual(pending.map(\.space.id), [project.id])
    check.record(try XCTUnwrap(pending.first), children: [])
    XCTAssertTrue(check.pending(in: photos()).isEmpty)
    XCTAssertEqual(check.verified(in: photos()).count, 2)
    XCTAssertTrue(GalleryPageCheck().verified(in: photos()).isEmpty)
  }

  func testRefreshRevealsOnlyReauthorizedUnchangedVisibleRowsBeforeResorting() throws {
    let space = gallerySpace("personal")
    func photo(_ name: String, tag: String = "a", folder: String = "album") -> GalleryListingPhoto {
      let parent = space.davRoot.appendingPathComponent(folder, isDirectory: true)
      return .init(
        space: space, folder: parent, folderID: "stable",
        item: .init(
          id: name, name: name, url: parent.appendingPathComponent(name),
          isFolder: false, size: 30, modifiedAt: nil, etag: "\"\(tag)\"",
          listedContentType: "image/jpeg"))
    }
    let a = photo("a.jpg")
    let b = photo("b.jpg")
    let c = photo("c.jpg")
    let previous = [b, c, a]
    let new = photo("d.jpg")
    let current = [a, photo("c.jpg", tag: "changed"), new, b]
    let window = GalleryPageCheck.continuing(previous, in: current)
    XCTAssertEqual(window.map(\.id), [b.id, a.id])
    var proof = GalleryPageCheck()
    XCTAssertTrue(proof.verified(in: window).isEmpty)
    proof.record(a, children: [a.item, new.item, photo("b.jpg", tag: "other").item])
    XCTAssertEqual(proof.verified(in: window).map(\.id), [a.id])
    XCTAssertTrue(proof.pending(in: window).isEmpty)
    XCTAssertTrue(
      GalleryPageCheck.continuing(previous, in: [photo("a.jpg", folder: "moved")]).isEmpty)
    XCTAssertTrue(GalleryPageCheck.continuing(previous, in: [b, b]).isEmpty)
    XCTAssertTrue(GalleryPageCheck.continuing(previous, in: []).isEmpty)
    XCTAssertTrue(GalleryPageCheck.continuing([], in: current).isEmpty)
  }

  func testGalleryRequiresOneExactLiveVersionBeforeShowingOrOpening() {
    let space = gallerySpace("personal")
    func item(_ tag: String? = "\"1\"", id: String = "id", kind: String = "image/jpeg") -> CloudItem
    {
      CloudItem(
        id: id, name: "media.jpg", url: space.davRoot.appendingPathComponent("media.jpg"),
        isFolder: false, size: 20, modifiedAt: nil, etag: tag, listedContentType: kind)
    }
    let row = GalleryListingPhoto(
      space: space, folder: space.davRoot, folderID: space.rootItemID, item: item())
    XCTAssertTrue(row.isVerified(in: [item()]))
    XCTAssertFalse(row.isVerified(in: []))
    XCTAssertFalse(row.isVerified(in: [item(), item()]))
    XCTAssertFalse(row.isVerified(in: [item(nil)]))
    XCTAssertFalse(row.isVerified(in: [item("W/\"1\"")]))
    XCTAssertFalse(row.isVerified(in: [item("\"2\"")]))
    XCTAssertFalse(row.isVerified(in: [item(id: "other")]))
    XCTAssertFalse(row.isVerified(in: [item(kind: "video/mp4")]))
  }

  @MainActor
  func testGalleryChoicesArePrivateToOneSignInAndDetachedWritersStop() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let inaccessible = GalleryPreferences(storageUnavailable: true)
    XCTAssertTrue(inaccessible.unavailable)
    XCTAssertEqual(inaccessible.mode, .selected)
    XCTAssertTrue(inaccessible.selectedIDs.isEmpty)
    let file = GalleryPreferences.url(directory: dir, accountID: "A")
    let original = GalleryPreferences(file: file)
    original.mode = .selected
    original.selectedIDs = [Data("space-1".utf8)]
    original.includeVideos = true
    XCTAssertFalse(original.failed)
    original.detach()
    original.mode = .all
    let restored = GalleryPreferences(file: file)
    XCTAssertEqual(restored.mode, .selected)
    XCTAssertTrue(restored.includeVideos)
    XCTAssertEqual(restored.selectedIDs, [Data("space-1".utf8)])
    let other = GalleryPreferences(file: GalleryPreferences.url(directory: dir, accountID: "B"))
    XCTAssertEqual(other.mode, .all)
    XCTAssertFalse(other.includeVideos)
    XCTAssertTrue(other.selectedIDs.isEmpty)
    try Data("bad data".utf8).write(to: file)
    let unreadable = GalleryPreferences(file: file)
    XCTAssertTrue(unreadable.failed)
    XCTAssertTrue(unreadable.unavailable)
    XCTAssertEqual(unreadable.mode, .selected)
    XCTAssertTrue(unreadable.selectedIDs.isEmpty)
    unreadable.mode = .all
    XCTAssertEqual(try Data(contentsOf: file), Data("bad data".utf8))
  }

  private func gallerySpace(_ name: String, personal: Bool = true) -> CloudSpace {
    CloudSpace(
      id: name, name: name, davRoot: URL(string: "https://example.invalid/dav/spaces/\(name)/")!,
      rootItemID: "\(name)-root", isProject: !personal, isPersonal: personal)
  }

  private func galleryItem(
    _ name: String, in folder: URL, id: String? = nil, directory: Bool = false,
    mediaType: String = "image/jpeg", encrypted: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: id ?? name, name: name, url: folder.appendingPathComponent(name, isDirectory: directory),
      isFolder: directory, size: nil, modifiedAt: nil, etag: nil, isEncryptedBoundary: encrypted,
      listedContentType: directory ? nil : mediaType)
  }

  private func names(
    _ index: GalleryListings, _ spaces: [CloudSpace], source: GallerySource = .all
  ) -> [String] {
    index.photos(
      spaces: spaces, source: source, display: BrowserFileDisplay(), includeVideos: false
    )
    .map(\.item.name)
  }
}
