import Foundation
import XCTest

@testable import RaiunCore

private actor DisabledProjectSpaceFixtureTransport: HTTPTransport {
  private var responses: [HTTPResponse]
  private var requests = [URLRequest]()

  init(_ responses: [HTTPResponse]) { self.responses = responses }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    guard !responses.isEmpty else { throw CloudError.network }
    let response = responses.removeFirst()
    guard response.body.count <= maximumResponseBytes else { throw CloudError.responseTooLarge }
    return response
  }

  func recordedRequests() -> [URLRequest] { requests }
}

private actor DisabledProjectSpaceAdmission {
  private(set) var checks = 0

  func requireCurrent() { checks += 1 }
}

final class DisabledProjectSpaceClientTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test")!
  private var endpoint: URL { server.appendingPathComponent("graph/v1.0/drives") }
  private var account: CloudAccount {
    CloudAccount(id: "account", server: server, displayName: "Example")
  }
  private var credential: AccessCredential { .bearer("synthetic-token") }

  func testReturnsOnlyExplicitlyTrashedOrdinaryProjects() async throws {
    let rows = [
      drive("disabled", deleted: ["state": "trashed"]),
      drive("active"),
      drive("unknown", deleted: ["state": "archived"]),
      drive("missing-state", deleted: [:]),
      drive("personal", type: "personal", deleted: ["state": "trashed"]),
      drive(
        "vault", contentType: "application/vnd.opencloud.vault",
        deleted: ["state": "trashed"]),
      drive("unknown-type", type: "custom", deleted: ["state": "trashed"]),
    ]
    let transport = DisabledProjectSpaceFixtureTransport([reply(page(rows), url: endpoint)])
    let admission = DisabledProjectSpaceAdmission()

    let spaces = try await client(transport).list(credential: credential) {
      await admission.requireCurrent()
    }

    XCTAssertEqual(
      spaces,
      [
        DisabledProjectSpace(
          id: "disabled", name: "Space disabled", rootItemID: "root-placeholder",
          davRoot: server.appendingPathComponent("dav/spaces/disabled"))
      ])
    let admissionChecks = await admission.checks
    XCTAssertGreaterThanOrEqual(admissionChecks, 3)
    let requests = await transport.recordedRequests()
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests[0].httpMethod, "GET")
    XCTAssertEqual(requests[0].url?.path, "/graph/v1.0/drives")
    XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
    XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Cache-Control"), "no-store")
  }

  func testFollowsCompleteSameEndpointPaginationAndRejectsCrossPageDuplicateIDs() async throws {
    let next = "?page=2"
    let second = endpoint.appending(queryItems: [URLQueryItem(name: "page", value: "2")])
    let transport = DisabledProjectSpaceFixtureTransport([
      reply(
        page([drive("shared-id", deleted: ["state": "trashed"])], nextLink: next), url: endpoint),
      reply(page([drive("shared-id", deleted: ["state": "trashed"])]), url: second),
    ])
    do {
      _ = try await client(transport).list(credential: credential) {}
      XCTFail("Duplicate all-drive identity across pages was accepted")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    let requests = await transport.recordedRequests()
    XCTAssertEqual(requests.count, 2)
  }

  func testValidPaginationReturnsStableDisabledRows() async throws {
    let next = "?page=2"
    let second = endpoint.appending(queryItems: [URLQueryItem(name: "page", value: "2")])
    let transport = DisabledProjectSpaceFixtureTransport([
      reply(page([drive("active")], nextLink: next), url: endpoint),
      reply(page([drive("disabled", deleted: ["state": "trashed"])]), url: second),
    ])

    let spaces = try await client(transport).list(credential: credential) {}

    XCTAssertEqual(spaces.map(\.id), ["disabled"])
    let requests = await transport.recordedRequests()
    XCTAssertEqual(requests.map(\.url), [endpoint, second])
  }

  func testMalformedAndUnknownDisabledStateNeverBecomesDisabled() async throws {
    let malformedState = drive("bad-state", deleted: ["state": 9])
    let malformedDeleted = drive("bad-deleted", deleted: "trashed")
    for row in [malformedState, malformedDeleted] {
      let transport = DisabledProjectSpaceFixtureTransport([reply(page([row]), url: endpoint)])
      do {
        _ = try await client(transport).list(credential: credential) {}
        XCTFail("Malformed disabled metadata was accepted")
      } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    }

    let unknownState = drive("unknown-state", deleted: ["state": "retired"])
    let transport = DisabledProjectSpaceFixtureTransport([
      reply(page([unknownState]), url: endpoint)
    ])
    let spaces = try await client(transport).list(credential: credential) {}
    XCTAssertTrue(spaces.isEmpty)
  }

  func testMalformedProjectRootAndUntrustedDAVRootFailClosed() async throws {
    let missingRoot = drive("missing-root", deleted: ["state": "trashed"], root: NSNull())
    let wrongRootID = drive("wrong-id", deleted: ["state": "trashed"], rootID: 42)
    let foreignDAV = drive(
      "foreign-dav", deleted: ["state": "trashed"],
      davRoot: "https://other.example.test/dav/spaces/foreign")
    let wrongDAVPath = drive(
      "wrong-path", deleted: ["state": "trashed"],
      davRoot: "https://cloud.example.test/dav/spaces/one/two")

    for row in [missingRoot, wrongRootID] {
      let transport = DisabledProjectSpaceFixtureTransport([reply(page([row]), url: endpoint)])
      do {
        _ = try await client(transport).list(credential: credential) {}
        XCTFail("Malformed project root was accepted")
      } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    }

    for row in [foreignDAV, wrongDAVPath] {
      let transport = DisabledProjectSpaceFixtureTransport([reply(page([row]), url: endpoint)])
      do {
        _ = try await client(transport).list(credential: credential) {}
        XCTFail("Untrusted project DAV root was accepted")
      } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
    }
  }

  func testForeignAndWrongPathPaginationAreRejectedBeforeCredentialIsSent() async throws {
    let links = [
      "https://other.example.test/graph/v1.0/drives",
      "/graph/v1.0/me/drives?page=2",
      "/graph/v1.0/drives/child?page=2",
    ]
    for link in links {
      let transport = DisabledProjectSpaceFixtureTransport([
        reply(page([], nextLink: link), url: endpoint)
      ])
      do {
        _ = try await client(transport).list(credential: credential) {}
        XCTFail("Untrusted pagination URL was accepted")
      } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      let requests = await transport.recordedRequests()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testPermissionFailureDoesNotFallbackToMemberDriveListing() async throws {
    let transport = DisabledProjectSpaceFixtureTransport([
      HTTPResponse(status: 403, body: Data(), url: endpoint)
    ])
    do {
      _ = try await client(transport).list(credential: credential) {}
      XCTFail("Denied all-drive inventory was accepted")
    } catch { XCTAssertEqual(error as? CloudError, .http(403)) }
    let requests = await transport.recordedRequests()
    XCTAssertEqual(requests.map(\.url), [endpoint])

    let mismatched = DisabledProjectSpaceFixtureTransport([
      HTTPResponse(status: 403, body: Data(), url: server.appending(path: "unexpected"))
    ])
    do {
      _ = try await client(mismatched).list(credential: credential) {}
      XCTFail("A denial from an unexpected endpoint was trusted")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
  }

  func testContentRangeAndMalformedPaginationAreRejected() async throws {
    let ranged = DisabledProjectSpaceFixtureTransport([
      HTTPResponse(status: 200, body: page([]), contentRange: "items 0-0/2", url: endpoint)
    ])
    do {
      _ = try await client(ranged).list(credential: credential) {}
      XCTFail("Partial response was accepted")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }

    let malformedLink = page([], rawNextLink: 7)
    let malformed = DisabledProjectSpaceFixtureTransport([reply(malformedLink, url: endpoint)])
    do {
      _ = try await client(malformed).list(credential: credential) {}
      XCTFail("Malformed pagination link was accepted")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
  }

  private func client(_ transport: any HTTPTransport) -> DisabledProjectSpaceClient {
    DisabledProjectSpaceClient(account: account, transport: transport)
  }

  private func reply(_ body: Data, url: URL) -> HTTPResponse {
    HTTPResponse(status: 200, body: body, url: url)
  }

  private func page(
    _ rows: [[String: Any]], nextLink: String? = nil, rawNextLink: Any? = nil
  ) -> Data {
    var object: [String: Any] = ["value": rows]
    if let rawNextLink {
      object["@odata.nextLink"] = rawNextLink
    } else if let nextLink {
      object["@odata.nextLink"] = nextLink
    }
    return try! JSONSerialization.data(withJSONObject: object)
  }

  private func drive(
    _ id: String, type: Any = "project", contentType: Any? = nil,
    deleted: Any? = nil, root: Any? = nil, rootID: Any = "root-placeholder",
    davRoot: String? = nil
  ) -> [String: Any] {
    var row: [String: Any] = ["id": id, "name": "Space \(id)", "driveType": type]
    if let contentType { row["@libre.graph.contentType"] = contentType }
    var rootObject: [String: Any] = [
      "id": rootID,
      "webDavUrl": davRoot ?? "https://cloud.example.test/dav/spaces/\(id)",
    ]
    if let deleted { rootObject["deleted"] = deleted }
    if let root { row["root"] = root } else { row["root"] = rootObject }
    return row
  }
}
