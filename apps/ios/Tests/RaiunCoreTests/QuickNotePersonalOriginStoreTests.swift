import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class QuickNotePersonalOriginStoreTests: XCTestCase {
  func testExactPersonalOriginSurvivesReopenAndAccountRemovalDropsIt() async throws {
    let directory = try temporaryLibrary()
    let first = account()
    let second = account()
    let store = QuickNotePersonalOriginStore(library: directory)
    let one = space(account: first)
    let two = space(account: second)
    try store.save(one, account: first)
    try store.save(two, account: second)
    let reopened = QuickNotePersonalOriginStore(library: directory)
    XCTAssertEqual(try reopened.load(account: first)?.rootURL, one.davRoot)
    XCTAssertEqual(try reopened.load(account: first)?.folderID, one.rootItemID)
    let foreign = account()
    XCTAssertNil(try reopened.load(account: foreign))
    let serverChange = account(id: first.id, address: "https://other.example.test")
    XCTAssertThrowsError(try reopened.load(account: serverChange))
    try TextDraftStore(library: directory).removeAccount(first.id)
    XCTAssertNil(try reopened.load(account: first))
    XCTAssertEqual(try reopened.load(account: second)?.rootURL, two.davRoot)
  }

  func testRejectsProjectUnknownKindAndUnrelatedOrigin() async throws {
    let directory = try temporaryLibrary()
    let valid = account()
    let store = QuickNotePersonalOriginStore(library: directory)
    for candidate in [
      space(account: valid, personal: false, project: true),
      space(account: valid, personal: nil),
      space(account: valid, personal: true, project: true),
      space(account: account(address: "https://foreign.example.test")),
    ] {
      XCTAssertThrowsError(try store.save(candidate, account: valid))
      XCTAssertNil(try store.load(account: valid))
    }
  }

  private func account(
    id: String = UUID().uuidString, address: String = "https://cloud.example.test"
  )
    -> CloudAccount
  {
    CloudAccount(id: id, server: URL(string: address)!, displayName: "Synthetic")
  }

  private func space(account: CloudAccount, personal: Bool? = true, project: Bool? = false)
    -> CloudSpace
  {
    CloudSpace(
      id: "drive", name: "Personal",
      davRoot: account.server.appendingPathComponent("dav/spaces/root"),
      rootItemID: "root", isProject: project, isPersonal: personal)
  }

  private func temporaryLibrary() throws -> URL {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: path) }
    return path
  }
}
