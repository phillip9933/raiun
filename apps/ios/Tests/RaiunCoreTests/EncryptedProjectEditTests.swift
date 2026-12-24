import Foundation
import XCTest

@testable import RaiunCore

final class EncryptedProjectEditTests: XCTestCase {
  private typealias Fixture = EncryptedSpaceFixtures
  private let server = Fixture.account.server
  private var discovery: URL { server.appendingPathComponent("graph/v1.0/me/drives") }
  private var destination: URL { server.appendingPathComponent("graph/v1.0/drives/root") }
  private let access = FileVersionsFixtures.credential
  private var proof: HTTPResponse {
    HTTPResponse(status: 207, body: Data(Fixture.xml().utf8), url: Fixture.root)
  }
  private func page(_ change: [String: Any] = [:], patch: Bool = false) throws -> HTTPResponse {
    var drive = Fixture.drive(id: "root")
    drive["driveType"] = "project"
    drive["description"] = "Before"
    drive["quota"] = ["total": 100, "used": 10]
    drive.merge(change) { _, value in value }
    let body: [String: Any] = patch ? drive : ["value": [drive]]
    return HTTPResponse(
      status: 200, body: try JSONSerialization.data(withJSONObject: body),
      url: patch ? destination : discovery)
  }
  private func binding() async throws -> EncryptedSpaceMembership {
    let rows = try await OpenCloudClient(
      account: Fixture.account, transport: EditServer([try page()])
    ).listEncryptedSpaces(credential: access)
    return EncryptedSpaceMembership(
      locator: try XCTUnwrap(rows.first), verifiedProof: Data(Fixture.token.utf8), session: UUID())
  }

  func testEncryptedProjectEditOnlySendsReviewedFieldAndRechecksProof() async throws {
    let vault = try await binding()
    let edits: [(ProjectSpaceRenameClient.VaultField, [String: Any])] = [
      (.name("Updated"), ["name": "Updated"]), (.description("After"), ["description": "After"]),
      (.quota(200), ["quota": ["total": 200, "used": 10]]),
    ]
    for (field, values) in edits {
      let server = try EditServer([page(), proof, page(values, patch: true), page(values), proof])
      try await ProjectSpaceRenameClient(account: Fixture.account, transport: server).editVault(
        vault, field: field, credential: access, requireCurrent: {})
      let requests = await server.requests
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "PATCH", "GET", "PROPFIND"])
      let payload = try XCTUnwrap(requests[2].httpBody)
      let object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
      XCTAssertEqual(Set(object.keys), Set(values.keys))
      XCTAssertEqual(requests[2].url, destination)
      XCTAssertNil(requests[2].url?.query)
      XCTAssertFalse(String(decoding: payload, as: UTF8.self).contains(Fixture.token))
    }
  }

  func testEncryptedProjectEditRefusesWrongBoundaryOrConcurrentChanges() async throws {
    let vault = try await binding()
    for change: [String: Any] in [
      ["driveType": "personal"], ["@libre.graph.contentType": NSNull()], ["description": "Changed"],
      ["name": "Changed"], ["id": "other"],
    ] {
      let server = try EditServer([page(change), proof])
      do {
        try await ProjectSpaceRenameClient(account: Fixture.account, transport: server).editVault(
          vault, field: .description("After"), credential: access, requireCurrent: {})
        XCTFail("Stale project admitted")
      } catch {}
      let requests = await server.requests
      XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }
  }

  func testFailedEncryptedProjectReadbackAndLostReplyNeverRepeat() async throws {
    let vault = try await binding()
    let values = ["name": "Updated"]
    let wrong = HTTPResponse(
      status: 207, body: Data(Fixture.xml(id: "other").utf8), url: Fixture.root)
    for responses in [
      [], try [page(values, patch: true), page(values), wrong], try [page(patch: true)],
    ] {
      let server = try EditServer([page(), proof] + responses)
      do {
        try await ProjectSpaceRenameClient(account: Fixture.account, transport: server).editVault(
          vault, field: .name("Updated"), credential: access, requireCurrent: {})
        XCTFail("Unverified response")
      } catch {
        XCTAssertEqual(error as? ProjectSpaceRenameError, .outcomeUncertain)
      }
      let requests = await server.requests
      XCTAssertEqual(requests.filter { $0.httpMethod == "PATCH" }.count, 1)
    }
  }
}

private actor EditServer: HTTPTransport {
  private var responses: [HTTPResponse]
  private(set) var requests: [URLRequest] = []
  init(_ responses: [HTTPResponse]) { self.responses = responses }
  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    guard !responses.isEmpty else { throw CloudError.network }
    return responses.removeFirst()
  }
}

extension EncryptedProjectEditTests {
  func testProjectOnLaterPageAndUntrustedOrAliasedPages() async throws {
    let vault = try await binding()
    let next = try XCTUnwrap(URL(string: discovery.absoluteString + "?page=2"))
    let drive = try page()
    let first = try HTTPResponse(
      status: 200, body: Fixture.page([], next: next.absoluteString).body, url: discovery)
    let good = HTTPResponse(status: 200, body: drive.body, url: next)
    let valid = EditServer([first, good, proof])
    try await OpenCloudClient(account: Fixture.account, transport: valid).verifyEncryptedProject(
      vault, credential: access, requireCurrent: {})
    let requests = await valid.requests
    XCTAssertEqual(requests.map(\.url), [discovery, next, Fixture.root])
    let foreign = try HTTPResponse(
      status: 200,
      body: Fixture.page([], next: "https://elsewhere.example.test/graph/v1.0/me/drives").body,
      url: discovery)
    let duplicate = try HTTPResponse(
      status: 200, body: Fixture.page([Fixture.drive(id: "other")], next: next.absoluteString).body,
      url: discovery)
    for invalid in [foreign, duplicate] {
      let blocked = EditServer([invalid, good, proof])
      do {
        try await OpenCloudClient(account: Fixture.account, transport: blocked)
          .verifyEncryptedProject(vault, credential: access, requireCurrent: {})
        XCTFail("Untrusted inventory")
      } catch {}
      let sent = await blocked.requests
      XCTAssertEqual(sent.map(\.url), [discovery])
    }
  }
}
