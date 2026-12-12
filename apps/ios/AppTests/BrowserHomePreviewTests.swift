import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class BrowserHomePreviewTests: XCTestCase {
  private let account = CloudAccount(
    id: "current", server: URL(string: "https://example.invalid/drive")!, displayName: "Sample")

  private var space: CloudSpace {
    CloudSpace(
      id: "personal", name: "Personal",
      davRoot: account.server.appendingPathComponent("dav/spaces/box"),
      rootItemID: "box", isPersonal: true)
  }

  func testUsesOnlyThreeDistinctOrdinaryVisibleItemsInInputOrder() {
    let rows = [
      candidate(".hidden.txt"), candidate("inside.txt", parent: "encrypted.vAuLt"),
      candidate("z-last.txt"), candidate("z-last.txt"), candidate("a-first.txt"),
      candidate("Project.folder", folder: true), candidate("overflow.txt"),
    ]
    XCTAssertEqual(
      preview(rows, display: BrowserFileDisplay(showExtensions: false)).map(\.name),
      ["z-last", "a-first", "Project.folder"])
    XCTAssertEqual(
      preview(rows, display: BrowserFileDisplay(showHidden: true)).map(\.name),
      [".hidden.txt", "z-last.txt", "a-first.txt"])
  }

  func testRejectsUnknownAccountsSpacesRootsOriginsAndVaultMediaType() {
    let other = URL(string: "https://other.invalid/drive/dav/spaces/box/")!
    let changedRoot = account.server.appendingPathComponent("dav/spaces/other")
    let rows = [
      candidate("other-account.txt", accountID: "other"),
      candidate("other-space.txt", spaceID: "other"),
      candidate("stale-root.txt", expectedRoot: changedRoot),
      candidate("outside.txt", root: changedRoot),
      candidate("other-server.txt", root: other),
      candidate("encrypted", contentType: "application/vnd.opencloud.vault"),
      candidate("verified.txt", expectedRoot: space.davRoot),
    ]
    XCTAssertEqual(preview(rows).map(\.name), ["verified.txt"])
  }

  func testAmbiguousSpaceAndMismatchedOrUnvalidatedURLsHaveNoPreview() {
    let duplicate = CloudSpace(
      id: space.id, name: "Other",
      davRoot: account.server.appendingPathComponent("dav/spaces/other"),
      rootItemID: "other")
    XCTAssertTrue(
      BrowserHomePreview.admitted(
        [candidate("verified.txt")], account: account, spaces: [space, duplicate],
        display: BrowserFileDisplay()
      ).isEmpty)
    let root = space.davRoot.absoluteString
    let rows = [
      BrowserHomePreview.Candidate(
        accountID: account.id, spaceID: space.id, resourceID: "mismatch",
        url: URL(string: "\(root)/actual.txt")!, name: "different.txt"),
      BrowserHomePreview.Candidate(
        accountID: account.id, spaceID: space.id, resourceID: "with-query",
        url: URL(string: "\(root)/actual.txt?query=1")!, name: "actual.txt"),
      BrowserHomePreview.Candidate(
        accountID: account.id, spaceID: space.id, resourceID: "encoded",
        url: URL(string: "\(root)/hidden%2EVault/secret.txt")!, name: "secret.txt"),
    ]
    XCTAssertTrue(preview(rows).isEmpty)
  }

  private func preview(
    _ candidates: [BrowserHomePreview.Candidate], display: BrowserFileDisplay = BrowserFileDisplay()
  ) -> [BrowserHomePreview] {
    BrowserHomePreview.admitted(candidates, account: account, spaces: [space], display: display)
  }

  private func candidate(
    _ name: String, accountID: String = "current", spaceID: String = "personal", root: URL? = nil,
    expectedRoot: URL? = nil, parent: String? = nil, folder: Bool = false,
    contentType: String? = nil
  ) -> BrowserHomePreview.Candidate {
    let base = root ?? space.davRoot
    let directory = parent.map { base.appendingPathComponent($0, isDirectory: true) } ?? base
    return BrowserHomePreview.Candidate(
      accountID: accountID, spaceID: spaceID, resourceID: name,
      url: directory.appendingPathComponent(name, isDirectory: folder), name: name,
      expectedRoot: expectedRoot, contentType: contentType)
  }
}
