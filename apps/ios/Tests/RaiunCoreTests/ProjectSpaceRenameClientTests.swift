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

  private func described(_ description: String?) -> String {
    let field = description.map { ",\"description\":\"\($0)\"" } ?? ""
    return
      #"{"value":[{"id":"storage$project","name":"Old name","driveType":"project","root":{"id":"storage$project","webDavUrl":"https://example.test/install/dav/spaces/storage$project"}}]}"#
      .replacingOccurrences(of: #""driveType":"project""#, with: #""driveType":"project"\#(field)"#)
  }

  private func describedDrive(_ description: String?) -> String {
    guard let description else { return Self.drive }
    return Self.drive.replacingOccurrences(
      of: #""driveType":"project""#, with: #""driveType":"project","description":"\#(description)""#
    )
  }

  private func captured(description: String) async throws -> CloudSpace {
    let transport = ProjectSpaceRenameTransport([Reply(200, described(description))])
    let spaces = try await OpenCloudClient(account: Self.account, transport: transport)
      .listSpaces(credential: Self.credential)
    return try XCTUnwrap(spaces.first)
  }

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

  func testDescriptionNormalizationAndBounds() throws {
    XCTAssertEqual(try ProjectSpaceRenameClient.normalizedDescription("  hello \n"), "hello")
    XCTAssertEqual(try ProjectSpaceRenameClient.normalizedDescription(" \n "), "")
    XCTAssertThrowsError(
      try ProjectSpaceRenameClient.normalizedDescription(String(repeating: "x", count: 513)))
    XCTAssertThrowsError(
      try ProjectSpaceRenameClient.normalizedDescription(String(repeating: "é", count: 1_025)))
    XCTAssertThrowsError(try ProjectSpaceRenameClient.normalizedDescription("bad\u{0000}value"))
    let maximum = try ProjectSpaceRenameClient.normalizedDescription(
      String(repeating: "🧪", count: 512))
    XCTAssertEqual(maximum.utf8.count, 2_048)
  }

  func testMaximumUnicodeDescriptionFitsDescriptionPatchEnvelope() async throws {
    let captured = try await captured(description: "Before")
    let value = String(repeating: "🧪", count: 512)
    let transport = ProjectSpaceRenameTransport([
      Reply(200, described("Before")), Reply(200, describedDrive(value)),
      Reply(200, described(value)),
    ])
    _ = try await ProjectSpaceRenameClient(account: Self.account, transport: transport)
      .updateDescription(captured, to: value, credential: Self.credential, requireCurrent: {})
    let requests = await transport.requests
    let body = try XCTUnwrap(requests[1].httpBody)
    XCTAssertGreaterThan(body.count, 2_048)
    XCTAssertLessThanOrEqual(body.count, 4_096)
    XCTAssertEqual(
      try JSONDecoder().decode([String: String].self, from: body), ["description": value])
  }

  func testDescriptionPatchIsIsolatedAndReturnsFreshPresentation() async throws {
    let captured = try await captured(description: "Before")
    let transport = ProjectSpaceRenameTransport([
      Reply(200, described("Before")), Reply(200, describedDrive("After")),
      Reply(200, described("After")),
    ])
    let updated = try await ProjectSpaceRenameClient(account: Self.account, transport: transport)
      .updateDescription(captured, to: "  After  ", credential: Self.credential, requireCurrent: {})
    XCTAssertEqual(updated.presentation?.description, "After")
    let requests = await transport.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PATCH", "GET"])
    XCTAssertEqual(requests[1].url?.path, "/install/graph/v1.0/drives/storage$project")
    XCTAssertEqual(
      try JSONDecoder().decode([String: String].self, from: XCTUnwrap(requests[1].httpBody)),
      ["description": "After"])
  }

  func testDescriptionPreflightValidatesAcrossGraphPages() async throws {
    let captured = try await captured(description: "Before")
    let firstPage = described("Before").replacingOccurrences(
      of: "]}",
      with:
        #"],"@odata.nextLink":"https://example.test/install/graph/v1.0/me/drives?$skiptoken=next"}"#
    )
    let secondPage =
      #"{"value":[{"id":"storage$other","name":"Other","driveType":"project","root":{"id":"storage$other","webDavUrl":"https://example.test/install/dav/spaces/storage$other"}}]}"#
    let transport = ProjectSpaceRenameTransport([
      Reply(200, firstPage), Reply(200, secondPage), Reply(200, describedDrive("After")),
      Reply(200, described("After")),
    ])
    _ = try await ProjectSpaceRenameClient(account: Self.account, transport: transport)
      .updateDescription(captured, to: "After", credential: Self.credential, requireCurrent: {})
    let requests = await transport.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PATCH", "GET"])
    XCTAssertEqual(requests[1].url?.query, "$skiptoken=next")
  }

  func testStaleDescriptionNameAndMalformedRawDescriptionNeverPatch() async throws {
    let captured = try await captured(description: "Before")
    let staleName = described("Before").replacingOccurrences(of: "Old name", with: "Changed name")
    let staleDescription = described("Other")
    let wrongType = described("Before").replacingOccurrences(
      of: #""description":"Before""#, with: #""description":7"#)
    let tooLong = described(String(repeating: "x", count: 513))
    for (body, expectedError) in [
      (staleName, ProjectSpaceRenameError.changed),
      (staleDescription, .changed), (wrongType, nil), (tooLong, nil),
    ] as [(String, ProjectSpaceRenameError?)] {
      let transport = ProjectSpaceRenameTransport([Reply(200, body)])
      do {
        _ = try await ProjectSpaceRenameClient(account: Self.account, transport: transport)
          .updateDescription(captured, to: "After", credential: Self.credential, requireCurrent: {})
        XCTFail("Stale or malformed raw metadata must block mutation")
      } catch {
        if let expectedError {
          XCTAssertEqual(error as? ProjectSpaceRenameError, expectedError)
        } else {
          XCTAssertEqual(error as? CloudError, .invalidResponse)
        }
      }
      let requests = await transport.requests
      XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }
  }

  func testDescriptionNoOpAndExplicitClear() async throws {
    let capturedSpace = try await captured(description: "Before")
    let noOp = ProjectSpaceRenameTransport([Reply(200, described("Before"))])
    _ = try await ProjectSpaceRenameClient(account: Self.account, transport: noOp)
      .updateDescription(
        capturedSpace, to: " Before ", credential: Self.credential, requireCurrent: {})
    let noOpRequests = await noOp.requests
    XCTAssertEqual(noOpRequests.map(\.httpMethod), ["GET"])

    let emptyCaptured = try await captured(description: "Before")
    let clear = ProjectSpaceRenameTransport([
      Reply(200, described("Before")), Reply(200, describedDrive("")),
      Reply(200, described(nil)),
    ])
    let result = try await ProjectSpaceRenameClient(account: Self.account, transport: clear)
      .updateDescription(emptyCaptured, to: "  ", credential: Self.credential, requireCurrent: {})
    XCTAssertNil(result.presentation?.description)
    let clearRequests = await clear.requests
    XCTAssertEqual(clearRequests.map(\.httpMethod), ["GET", "PATCH", "GET"])
    XCTAssertEqual(
      try JSONDecoder().decode(
        [String: String].self, from: XCTUnwrap(clearRequests[1].httpBody)),
      ["description": ""])
  }

  func testDescriptionPatchOrFreshReadMismatchIsUncertain() async throws {
    let captured = try await captured(description: "Before")
    let missingPatchDescription = Self.drive
    let wrongFresh = described("Before")
    for replies in [
      [Reply(200, described("Before")), Reply(200, missingPatchDescription)],
      [
        Reply(200, described("Before")), Reply(200, describedDrive("After")),
        Reply(200, wrongFresh),
      ],
    ] {
      let transport = ProjectSpaceRenameTransport(replies)
      do {
        _ = try await ProjectSpaceRenameClient(account: Self.account, transport: transport)
          .updateDescription(captured, to: "After", credential: Self.credential, requireCurrent: {})
        XCTFail("A mismatched patch or reread is ambiguous")
      } catch { XCTAssertEqual(error as? ProjectSpaceRenameError, .outcomeUncertain) }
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
