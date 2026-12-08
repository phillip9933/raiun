import Foundation
import XCTest

@testable import RaiunCore

final class NewTextDraftOriginTests: XCTestCase {
  private let space = SearchFixtures.space
  private var parent: URL { space.davRoot.appendingPathComponent("Archive") }
  private var folder: URL { parent.appendingPathComponent("Drafts") }

  func testPersonalAndProjectOriginsRequireExactReadOnlyAncestry() async throws {
    for kind in ["personal", "project"] {
      let transport = SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([drive(kind: kind)]),
        metadata(space.davRoot, id: space.rootItemID),
        metadata(parent, id: "archive"), metadata(folder, id: "drafts"),
      ])
      try await verify(transport)
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "PROPFIND", "PROPFIND"])
      XCTAssertEqual(Array(requests.dropFirst().map(\.url)), [space.davRoot, parent, folder])
      XCTAssertTrue(
        requests.dropFirst().allSatisfy { $0.value(forHTTPHeaderField: "Depth") == "0" })
    }
  }

  func testVirtualMissingMalformedAndDeletedDriveTypesNeverReachDAV() async throws {
    var trashed = drive(kind: "personal")
    trashed["root"] =
      [
        "id": space.rootItemID, "webDavUrl": space.davRoot.absoluteString,
        "deleted": ["state": "trashed"],
      ] as [String: Any]
    for row in [drive(kind: "virtual"), drive(kind: nil), drive(kind: true), trashed] {
      let transport = SearchFixtureTransport([try EncryptedSpaceFixtures.page([row])])
      do {
        try await verify(transport)
        XCTFail("An ineligible Graph drive was admitted")
      } catch {
        XCTAssertEqual(error as? OrdinaryPlacementError, .unverifiedMetadata)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }
  }

  func testDuplicateRootOnLaterPageNeverReachesDAV() async throws {
    let alias = EncryptedSpaceFixtures.drive(id: "alias", url: space.davRoot)
    let transport = SearchFixtureTransport([
      try EncryptedSpaceFixtures.page([drive(kind: "project")], next: "?page=2"),
      try EncryptedSpaceFixtures.page([alias]),
    ])
    do {
      try await verify(transport)
      XCTFail("A drive with an ambiguous DAV root was admitted")
    } catch {
      XCTAssertEqual(error as? OrdinaryPlacementError, .unverifiedMetadata)
    }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
  }

  func testEncryptedAncestorAndReplacedFolderAreRejected() async throws {
    let inventory = try EncryptedSpaceFixtures.page([drive(kind: "personal")])
    let root = metadata(space.davRoot, id: space.rootItemID)
    let encryptedParent = [inventory, root, metadata(parent, id: "archive", marker: "opaque")]
    let replacedFolder = [
      inventory, root, metadata(parent, id: "archive"), metadata(folder, id: "replacement"),
    ]
    for responses in [encryptedParent, replacedFolder] {
      let transport = SearchFixtureTransport(responses)
      do {
        try await verify(transport)
        XCTFail("A vault path or replaced folder was admitted")
      } catch {
        XCTAssertTrue(error is CloudError || error is OrdinaryPlacementError)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, responses.count)
    }
  }

  private func verify(_ transport: SearchFixtureTransport) async throws {
    try await OpenCloudClient(account: SearchFixtures.account, transport: transport)
      .verifyNewTextDraftFolder(
        folder, expectedID: "drafts", in: space,
        credential: SearchFixtures.credential)
  }

  private func drive(kind: Any?) -> [String: Any] {
    var row = EncryptedSpaceFixtures.drive(
      id: space.id, rootID: space.rootItemID, url: space.davRoot, encrypted: false)
    row["driveType"] = kind
    return row
  }

  private func metadata(_ url: URL, id: String, marker: String = "") -> HTTPResponse {
    SearchFixtures.report([
      SearchFixtures.row(url.absoluteString, id: id, folder: true, integrity: marker)
    ])
  }
}
