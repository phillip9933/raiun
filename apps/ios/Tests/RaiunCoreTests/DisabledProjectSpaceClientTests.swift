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
          accountID: "account", id: "disabled", name: "Space disabled",
          rootItemID: "root-placeholder",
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

  func testRestoreUsesExactRequestAndRequiresFreshActiveGraphAcknowledgement() async throws {
    let target = drive("disabled", deleted: ["state": "trashed"])
    let transport = DisabledProjectSpaceFixtureTransport([
      reply(page([target]), url: endpoint),
      HTTPResponse(status: 200, body: Data("{}".utf8), url: driveEndpoint("disabled")),
      reply(page([drive("disabled")]), url: endpoint),
    ])
    let client = client(transport)
    let captured = disabledSpace("disabled")

    try await client.restore(captured, credential: credential) {}

    let requests = await transport.recordedRequests()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PATCH", "GET"])
    let mutation = try XCTUnwrap(requests[1])
    XCTAssertEqual(mutation.url, driveEndpoint("disabled"))
    XCTAssertEqual(mutation.value(forHTTPHeaderField: "Restore"), "T")
    XCTAssertEqual(mutation.value(forHTTPHeaderField: "Content-Type"), "text/plain")
    XCTAssertEqual(mutation.httpBody, Data("{}".utf8))
  }

  func testRestoreRejectsChangedOrForeignCapturedRowsBeforeMutation() async throws {
    let staleTransport = DisabledProjectSpaceFixtureTransport([
      reply(
        page([drive("disabled", deleted: ["state": "trashed"], name: "Other name")]), url: endpoint)
    ])
    let staleClient = client(staleTransport)
    let captured = DisabledProjectSpace(
      accountID: "account", id: "disabled", name: "Space disabled", rootItemID: "root-placeholder",
      davRoot: server.appendingPathComponent("dav/spaces/disabled"))
    do {
      try await staleClient.restore(captured, credential: credential) {}
      XCTFail("A renamed Space passed the fresh restore preflight")
    } catch { XCTAssertEqual(error as? ProjectSpaceLifecycleError, .changed) }
    let staleRequests = await staleTransport.recordedRequests()
    XCTAssertEqual(staleRequests.map(\.httpMethod), ["GET"])

    let foreignTransport = DisabledProjectSpaceFixtureTransport([])
    let foreign = DisabledProjectSpace(
      accountID: "another-account", id: "disabled", name: "Space disabled",
      rootItemID: "root-placeholder", davRoot: server.appendingPathComponent("dav/spaces/disabled"))
    do {
      try await client(foreignTransport).restore(foreign, credential: credential) {}
      XCTFail("A row from another account was accepted")
    } catch { XCTAssertEqual(error as? ProjectSpaceLifecycleError, .changed) }
    let foreignRequests = await foreignTransport.recordedRequests()
    XCTAssertTrue(foreignRequests.isEmpty)
  }

  func testRestoreDoesNotRetryWhenFreshAcknowledgementStillShowsTrashed() async throws {
    let trashed = drive("disabled", deleted: ["state": "trashed"])
    let transport = DisabledProjectSpaceFixtureTransport([
      reply(page([trashed]), url: endpoint),
      HTTPResponse(status: 200, body: Data(), url: driveEndpoint("disabled")),
      reply(page([trashed]), url: endpoint),
    ])
    let client = client(transport)
    let captured = disabledSpace("disabled")
    do {
      try await client.restore(captured, credential: credential) {}
      XCTFail("A still-trashed Space was reported restored")
    } catch { XCTAssertEqual(error as? ProjectSpaceLifecycleError, .outcomeUncertain) }
    let requests = await transport.recordedRequests()
    XCTAssertEqual(requests.filter { $0.httpMethod == "PATCH" }.count, 1)
    XCTAssertEqual(requests.count, 3)
  }

  func testRestoreRejectsExplicitlyDifferentResponseIdentityEvenIfInventoryConverges() async throws
  {
    let transport = DisabledProjectSpaceFixtureTransport([
      reply(page([drive("disabled", deleted: ["state": "trashed"])]), url: endpoint),
      HTTPResponse(
        status: 200, body: Data(#"{"id":"another-drive"}"#.utf8),
        url: driveEndpoint("disabled")),
      reply(page([drive("disabled")]), url: endpoint),
    ])
    let client = client(transport)
    do {
      try await client.restore(disabledSpace("disabled"), credential: credential) {}
      XCTFail("A conflicting mutation response identity was ignored")
    } catch { XCTAssertEqual(error as? ProjectSpaceLifecycleError, .outcomeUncertain) }
    let requests = await transport.recordedRequests()
    XCTAssertEqual(requests.filter { $0.httpMethod == "PATCH" }.count, 1)
    XCTAssertEqual(requests.count, 2)
  }

  func testMalformedNonemptyRestoreAcknowledgementRequiresReview() async throws {
    let transport = DisabledProjectSpaceFixtureTransport([
      reply(page([drive("disabled", deleted: ["state": "trashed"])]), url: endpoint),
      HTTPResponse(status: 200, body: Data("not JSON".utf8), url: driveEndpoint("disabled")),
    ])
    do {
      try await client(transport).restore(disabledSpace("disabled"), credential: credential) {}
      XCTFail("Malformed restore acknowledgement was accepted")
    } catch { XCTAssertEqual(error as? ProjectSpaceLifecycleError, .outcomeUncertain) }
    let requests = await transport.recordedRequests()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PATCH"])
  }

  func testRestoreOwnerCancellationBeforeDispatchDoesNotSendMutation() async throws {
    let transport = DisabledProjectSpaceFixtureTransport([
      reply(page([drive("disabled", deleted: ["state": "trashed"])]), url: endpoint)
    ])
    let client = client(transport)
    let captured = disabledSpace("disabled")
    do {
      try await client.restore(captured, credential: credential) { throw CancellationError() }
      XCTFail("Restore proceeded after owner admission was revoked")
    } catch is CancellationError {
    } catch { XCTFail("Expected cancellation, got \(error)") }
    let requests = await transport.recordedRequests()
    XCTAssertEqual(requests.filter { $0.httpMethod == "PATCH" }.count, 0)
  }

  func testDisableUsesBodylessNoPurgeDeleteAndRequiresFreshTrashedAcknowledgement() async throws {
    let transport = DisabledProjectSpaceFixtureTransport([
      reply(page([drive("active")]), url: endpoint),
      HTTPResponse(status: 204, body: Data(), url: driveEndpoint("active")),
      reply(page([drive("active", deleted: ["state": "trashed"])]), url: endpoint),
    ])

    try await client(transport).disable(cloudSpace("active"), credential: credential) {}

    let requests = await transport.recordedRequests()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "DELETE", "GET"])
    let mutation = try XCTUnwrap(requests[1])
    XCTAssertEqual(mutation.url, driveEndpoint("active"))
    XCTAssertNil(mutation.url?.query)
    XCTAssertNil(mutation.httpBody)
    XCTAssertNil(mutation.value(forHTTPHeaderField: "Purge"))
    XCTAssertNil(mutation.value(forHTTPHeaderField: "Content-Type"))
    XCTAssertEqual(mutation.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
  }

  func testDisableRejectsTrashedOrChangedPreflightWithoutMutation() async throws {
    let transport = DisabledProjectSpaceFixtureTransport([
      reply(page([drive("active", deleted: ["state": "trashed"])]), url: endpoint)
    ])
    do {
      try await client(transport).disable(cloudSpace("active"), credential: credential) {}
      XCTFail("A disabled Space passed the active-state preflight")
    } catch { XCTAssertEqual(error as? ProjectSpaceLifecycleError, .changed) }
    let requests = await transport.recordedRequests()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
  }

  func testDisableRejectsIdentityChangedInFreshPreflight() async throws {
    let changedRows = [
      drive("active", name: "Renamed"),
      drive("active", rootID: "different-root"),
      drive("active", davRoot: "https://cloud.example.test/dav/spaces/other"),
      drive("other-id"),
    ]
    for row in changedRows {
      let transport = DisabledProjectSpaceFixtureTransport([reply(page([row]), url: endpoint)])
      do {
        try await client(transport).disable(cloudSpace("active"), credential: credential) {}
        XCTFail("A changed project identity passed the disable preflight")
      } catch { XCTAssertEqual(error as? ProjectSpaceLifecycleError, .changed) }
      let requests = await transport.recordedRequests()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }
  }

  func testDisableDoesNotRetryWhenResponseOrFreshStateIsUnconfirmed() async throws {
    let stillActive = DisabledProjectSpaceFixtureTransport([
      reply(page([drive("active")]), url: endpoint),
      HTTPResponse(status: 204, body: Data(), url: driveEndpoint("active")),
      reply(page([drive("active")]), url: endpoint),
    ])
    do {
      try await client(stillActive).disable(cloudSpace("active"), credential: credential) {}
      XCTFail("A still-active Space was reported disabled")
    } catch { XCTAssertEqual(error as? ProjectSpaceLifecycleError, .outcomeUncertain) }
    let stillActiveRequests = await stillActive.recordedRequests()
    XCTAssertEqual(stillActiveRequests.filter { $0.httpMethod == "DELETE" }.count, 1)

    let invalidAck = DisabledProjectSpaceFixtureTransport([
      reply(page([drive("active")]), url: endpoint),
      HTTPResponse(status: 204, body: Data("unexpected".utf8), url: driveEndpoint("active")),
    ])
    do {
      try await client(invalidAck).disable(cloudSpace("active"), credential: credential) {}
      XCTFail("A nonempty 204 response was accepted")
    } catch { XCTAssertEqual(error as? ProjectSpaceLifecycleError, .outcomeUncertain) }
    let invalidAckRequests = await invalidAck.recordedRequests()
    XCTAssertEqual(invalidAckRequests.filter { $0.httpMethod == "DELETE" }.count, 1)
    XCTAssertEqual(invalidAckRequests.count, 2)

    let unknownState = DisabledProjectSpaceFixtureTransport([
      reply(page([drive("active")]), url: endpoint),
      HTTPResponse(status: 204, body: Data(), url: driveEndpoint("active")),
      reply(page([drive("active", deleted: ["state": "archiving"])]), url: endpoint),
    ])
    do {
      try await client(unknownState).disable(cloudSpace("active"), credential: credential) {}
      XCTFail("An unknown deletion state was reported as disabled")
    } catch { XCTAssertEqual(error as? ProjectSpaceLifecycleError, .outcomeUncertain) }
    let unknownStateRequests = await unknownState.recordedRequests()
    XCTAssertEqual(unknownStateRequests.filter { $0.httpMethod == "DELETE" }.count, 1)
  }

  func testDisableOwnerCancellationBeforeDispatchDoesNotSendMutation() async throws {
    let transport = DisabledProjectSpaceFixtureTransport([
      reply(page([drive("active")]), url: endpoint)
    ])
    do {
      try await client(transport).disable(cloudSpace("active"), credential: credential) {
        throw CancellationError()
      }
      XCTFail("Disable proceeded after owner admission was revoked")
    } catch is CancellationError {
    } catch { XCTFail("Expected cancellation, got \(error)") }
    let requests = await transport.recordedRequests()
    XCTAssertEqual(requests.filter { $0.httpMethod == "DELETE" }.count, 0)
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

  private func disabledSpace(_ id: String) -> DisabledProjectSpace {
    DisabledProjectSpace(
      accountID: account.id, id: id, name: "Space \(id)", rootItemID: "root-placeholder",
      davRoot: server.appendingPathComponent("dav/spaces/\(id)"))
  }

  private func cloudSpace(_ id: String) -> CloudSpace {
    CloudSpace(
      id: id, name: "Space \(id)", davRoot: server.appendingPathComponent("dav/spaces/\(id)"),
      rootItemID: "root-placeholder", isProject: true)
  }

  private func reply(_ body: Data, url: URL) -> HTTPResponse {
    HTTPResponse(status: 200, body: body, url: url)
  }

  private func driveEndpoint(_ id: String) -> URL {
    endpoint.appendingPathComponent(id)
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
    davRoot: String? = nil, name: String? = nil
  ) -> [String: Any] {
    var row: [String: Any] = ["id": id, "name": name ?? "Space \(id)", "driveType": type]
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
