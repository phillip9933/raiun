import Foundation
import XCTest

@testable import RaiunCore

final class SpaceProjectDiscoveryTests: XCTestCase {
  func testProjectHintPreservesOrdinaryAndEncryptedInventory() async throws {
    let server = URL(string: "https://project.example.test")!
    let account = CloudAccount(id: "account", server: server, displayName: "Synthetic")
    let types: [Any] = ["project", "personal", "virtual", "unknown", "PROJECT", true, ["project"]]
    var rows: [[String: Any]] = types.enumerated().map { index, type in
      [
        "id": "space\(index)", "name": "Space \(index)", "driveType": type,
        "root": [
          "id": "root\(index)", "webDavUrl": "https://project.example.test/dav/spaces/\(index)",
        ],
      ]
    }
    rows.append([
      "id": "old", "name": "No type",
      "root": ["id": "old", "webDavUrl": "https://project.example.test/dav/spaces/old"],
    ])
    rows.append([
      "id": "vault", "name": "Encrypted", "driveType": ["malformed"],
      "@libre.graph.contentType": "application/vnd.opencloud.vault",
      "root": ["id": "vault", "webDavUrl": "https://project.example.test/dav/spaces/vault"],
    ])
    let response = HTTPResponse(
      status: 200, body: try JSONSerialization.data(withJSONObject: ["value": rows]))
    let spaces = try await OpenCloudClient(
      account: account, transport: SearchFixtureTransport([response])
    )
    .listSpaces(credential: .bearer("synthetic"))
    XCTAssertEqual(spaces.count, 8)
    XCTAssertEqual(spaces.map(\.isProject), [true, false, false, nil, nil, nil, nil, nil])
    let encrypted = try await OpenCloudClient(
      account: account, transport: SearchFixtureTransport([response])
    )
    .listEncryptedSpaces(credential: .bearer("synthetic"))
    XCTAssertEqual(encrypted.map(\.id), ["vault"])
  }

  func testHistoricalSpaceDecodeRemainsUnknownAndHintsRoundTrip() throws {
    let json = """
      {"id":"space","name":"Project",
       "davRoot":"https://project.example.test/dav/spaces/root","rootItemID":"root"}
      """
    let old = try JSONDecoder().decode(CloudSpace.self, from: Data(json.utf8))
    XCTAssertNil(old.isProject)
    let hints: [Bool?] = [nil, false, true]
    for hint in hints {
      let space = CloudSpace(
        id: old.id, name: old.name, davRoot: old.davRoot, rootItemID: old.rootItemID,
        isProject: hint)
      XCTAssertEqual(
        try JSONDecoder().decode(CloudSpace.self, from: JSONEncoder().encode(space)), space)
    }
  }
}
