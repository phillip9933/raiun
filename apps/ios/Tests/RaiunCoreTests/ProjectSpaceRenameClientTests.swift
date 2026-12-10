import Foundation
import XCTest

@testable import RaiunCore

private actor ProjectSpaceRenameTransport: HTTPTransport {
  struct Reply: Sendable {
    let status: Int
    let body: Data
    let url: URL?
    let contentRange: String?

    init(_ status: Int, _ json: String, url: URL? = nil, contentRange: String? = nil) {
      self.status = status
      body = Data(json.utf8)
      self.url = url
      self.contentRange = contentRange
    }
  }

  private var replies: [Reply]
  private(set) var requests = [URLRequest]()

  init(_ replies: [Reply]) { self.replies = replies }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    guard !replies.isEmpty else { throw CloudError.network }
    let reply = replies.removeFirst()
    return HTTPResponse(
      status: reply.status, body: reply.body, contentRange: reply.contentRange,
      url: reply.url ?? request.url)
  }
}

final class ProjectSpaceRenameClientTests: XCTestCase {
  private typealias Reply = ProjectSpaceRenameTransport.Reply
  private static let account = CloudAccount(
    id: "local-account", server: URL(string: "https://example.test/install")!,
    displayName: "Example")
  private static let credential = AccessCredential.bearer("synthetic")
  private static let drive =
    #"{"id":"storage$project","name":"Old name","driveType":"project","root":{"id":"storage$project","webDavUrl":"https://example.test/install/dav/spaces/storage$project"}}"#
  private static let listing =
    #"{"value":[{"id":"storage$project","name":"Old name","driveType":"project","root":{"id":"storage$project","webDavUrl":"https://example.test/install/dav/spaces/storage$project"}}]}"#
  private static let renamed = drive.replacingOccurrences(of: "Old name", with: "New name")
  private static let renamedListing = listing.replacingOccurrences(of: "Old name", with: "New name")

  private func space(name: String = "Old name") -> CloudSpace {
    CloudSpace(
      id: "storage$project", name: name,
      davRoot: URL(string: "https://example.test/install/dav/spaces/storage$project")!,
      rootItemID: "storage$project", isProject: true)
  }

  func testFreshIdentityThenSinglePatchReturnsVerifiedDrive() async throws {
    let transport = ProjectSpaceRenameTransport([
      Reply(200, Self.listing), Reply(200, Self.renamed), Reply(200, Self.renamedListing),
    ])
    let client = ProjectSpaceRenameClient(account: Self.account, transport: transport)
    let updated = try await client.rename(
      space(), to: "  New name  ", credential: Self.credential, requireCurrent: {})
    XCTAssertEqual(updated.name, "New name")
    let requests = await transport.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PATCH", "GET"])
    XCTAssertEqual(requests[0].url?.path, "/install/graph/v1.0/me/drives")
    XCTAssertEqual(requests[1].url?.path, "/install/graph/v1.0/drives/storage$project")
    XCTAssertTrue(
      requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic" })
    XCTAssertEqual(
      try JSONDecoder().decode([String: String].self, from: XCTUnwrap(requests[1].httpBody)),
      ["name": "New name"])
  }

  func testChangedBaselineAndInvalidNameNeverPatch() async throws {
    let changed = Self.listing.replacingOccurrences(of: "Old name", with: "Someone else renamed")
    let transport = ProjectSpaceRenameTransport([Reply(200, changed)])
    let client = ProjectSpaceRenameClient(account: Self.account, transport: transport)
    do {
      _ = try await client.rename(
        space(), to: "New name", credential: Self.credential, requireCurrent: {})
      XCTFail("A changed baseline must require a fresh user review")
    } catch { XCTAssertEqual(error as? ProjectSpaceRenameError, .changed) }
    do {
      _ = try await client.rename(
        space(), to: "Bad/name", credential: Self.credential, requireCurrent: {})
      XCTFail("Invalid names must fail before network")
    } catch { XCTAssertEqual(error as? ProjectSpaceRenameError, .invalidName) }
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 1)
  }

  func testAdmissionWithdrawnAfterFreshReadPreventsPatch() async throws {
    let transport = ProjectSpaceRenameTransport([Reply(200, Self.listing)])
    let client = ProjectSpaceRenameClient(account: Self.account, transport: transport)
    let gate = RenameAdmissionGate()
    do {
      _ = try await client.rename(
        space(), to: "New name", credential: Self.credential,
        requireCurrent: { try await gate.check() })
      XCTFail("The mutation must stop when its owning scene retires")
    } catch is CancellationError {
      // Expected: the fresh listing completed, but mutation admission did not.
    }
    let requests = await transport.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
  }

  func testNonProjectAndUncertainPatchAreNotRetried() async throws {
    let nonProject = CloudSpace(
      id: "storage$project", name: "Old name",
      davRoot: URL(string: "https://example.test/install/dav/spaces/storage$project")!,
      rootItemID: "storage$project", isProject: false)
    let untouched = ProjectSpaceRenameTransport([])
    let client = ProjectSpaceRenameClient(account: Self.account, transport: untouched)
    do {
      _ = try await client.rename(
        nonProject, to: "New name", credential: Self.credential, requireCurrent: {})
      XCTFail("Non-project drives are outside this action")
    } catch { XCTAssertEqual(error as? ProjectSpaceRenameError, .changed) }
    let untouchedRequests = await untouched.requests
    XCTAssertTrue(untouchedRequests.isEmpty)

    let uncertain = ProjectSpaceRenameTransport([Reply(200, Self.listing), Reply(500, "{}")])
    let uncertainClient = ProjectSpaceRenameClient(account: Self.account, transport: uncertain)
    do {
      _ = try await uncertainClient.rename(
        space(), to: "New name", credential: Self.credential, requireCurrent: {})
      XCTFail("A failed PATCH result is ambiguous")
    } catch { XCTAssertEqual(error as? ProjectSpaceRenameError, .outcomeUncertain) }
    let requests = await uncertain.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PATCH"])
  }

  func testWrongPatchIdentityOrStalePostRenameListingStaysUncertain() async throws {
    let wrongIdentity = Self.renamed.replacingOccurrences(
      of: "storage$project", with: "storage$other")
    let staleListing = Self.listing
    let partialListing = Reply(200, Self.renamedListing, contentRange: "items 0-0/2")
    for replies in [
      [Reply(200, Self.listing), Reply(200, wrongIdentity)],
      [Reply(200, Self.listing), Reply(200, Self.renamed), Reply(200, staleListing)],
      [Reply(200, Self.listing), Reply(200, Self.renamed), partialListing],
    ] {
      let transport = ProjectSpaceRenameTransport(replies)
      let client = ProjectSpaceRenameClient(account: Self.account, transport: transport)
      do {
        _ = try await client.rename(
          space(), to: "New name", credential: Self.credential, requireCurrent: {})
        XCTFail("A mismatched identity, stale listing or partial response is ambiguous")
      } catch { XCTAssertEqual(error as? ProjectSpaceRenameError, .outcomeUncertain) }
      let requests = await transport.requests
      XCTAssertEqual(
        requests.map(\.httpMethod),
        replies.count == 2 ? ["GET", "PATCH"] : ["GET", "PATCH", "GET"])
    }
  }
}

private actor RenameAdmissionGate {
  private var checks = 0

  func check() throws {
    checks += 1
    if checks >= 3 { throw CancellationError() }
  }
}
