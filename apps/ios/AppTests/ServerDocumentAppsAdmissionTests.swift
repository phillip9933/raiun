import Foundation
import RaiunCore
import XCTest

@testable import Raiun

@MainActor
final class ServerDocumentAppsAdmissionTests: XCTestCase {
  func testSampleModeAndChangedIdentityCannotAdmitTheBrowserHandoff() throws {
    let fixture = Fixture()
    let store = AppStore(testLibrary: FileLibrary())
    store.adoptUITest(account: fixture.account, space: fixture.space, items: [fixture.item],
      sampleMode: true)
    XCTAssertNil(store.serverDocumentAppsTarget(for: fixture.item))

    store.adoptUITest(account: fixture.account, space: fixture.space, items: [fixture.item],
      sampleMode: false)
    let target = try XCTUnwrap(store.serverDocumentAppsTarget(for: fixture.item))
    XCTAssertTrue(store.serverDocumentAppsTargetIsCurrent(target))
    store.adoptUITest(account: fixture.account, space: fixture.space, items: [])
    XCTAssertFalse(store.serverDocumentAppsTargetIsCurrent(target))
  }

  func testInactivePresentationCannotAcquireCredentials() async throws {
    let fixture = Fixture()
    let store = AppStore(testLibrary: FileLibrary())
    store.adoptUITest(account: fixture.account, space: fixture.space, items: [fixture.item],
      sampleMode: false)
    let target = try XCTUnwrap(store.serverDocumentAppsTarget(for: fixture.item))
    do {
      _ = try await store.serverDocumentChoices(target) { false }
      XCTFail("An inactive presentation tried to check server apps")
    } catch { XCTAssertEqual(error as? ServerDocumentAppError, .staleSelection) }
  }

  private struct Fixture {
    let account: SavedAccount
    let space: CloudSpace
    let item: CloudItem

    init() {
      let server = URL(string: "https://document-apps.example.test")!
      let root = server.appendingPathComponent("dav/spaces/root")
      account = SavedAccount(id: "document-apps", server: server, username: "owner", displayName: "Sample")
      space = CloudSpace(id: "synthetic-space", name: "Personal", davRoot: root, rootItemID: "root")
      item = CloudItem(id: "ordinary-file", name: "Report.txt", url: root.appendingPathComponent("Report.txt"),
        isFolder: false, size: 12, modifiedAt: nil, etag: "\"v1\"")
    }
  }
}
