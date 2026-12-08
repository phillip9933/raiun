import Foundation
import XCTest

@testable import RaiunCore

private actor ProjectSpaceCreationTransport: HTTPTransport {
  struct Reply: Sendable {
    let status: Int
    let data: Data
    let url: URL?

    init(_ status: Int, _ json: String, url: URL? = nil) {
      self.status = status
      data = Data(json.utf8)
      self.url = url
    }
  }

  private var replies: [Reply]
  private(set) var requests = [URLRequest]()

  init(_ replies: [Reply]) { self.replies = replies }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    guard !replies.isEmpty else { throw CloudError.network }
    let reply = replies.removeFirst()
    return HTTPResponse(status: reply.status, body: reply.data, url: reply.url ?? request.url)
  }
}

final class ProjectSpaceCreationClientTests: XCTestCase {
  private typealias Reply = ProjectSpaceCreationTransport.Reply
  private static let account = CloudAccount(
    id: "local-account", server: URL(string: "https://example.test/install")!,
    displayName: "Example")
  private static let credential = AccessCredential.bearer("synthetic")
  private static let me = Reply(200, #"{"id":"server-user"}"#)
  private static let allowed = Reply(200, #"{"permissions":["Drives.Create.all"]}"#)
  private static let drive = """
    {"id":"storage$created","name":"Project Earth","driveType":"project","root":{
      "id":"storage$created","webDavUrl":"https://example.test/install/dav/spaces/storage$created"}}
    """

  func testCreateRecordsExactAcknowledgementBeforeAnyDiscovery() async throws {
    let transport = ProjectSpaceCreationTransport([
      Self.me, Self.allowed, Reply(201, Self.drive),
    ])
    let client = ProjectSpaceCreationClient(account: Self.account, transport: transport)
    let result = try await client.create(
      name: "  Project Earth ", credential: Self.credential,
      beforeDispatch: { userID in
        XCTAssertEqual(userID, "server-user")
        let preceding = await transport.requests
        XCTAssertEqual(preceding.count, 2)
      },
      recordAcknowledgement: { receipt in
        XCTAssertEqual(receipt.graphUserID, "server-user")
        XCTAssertEqual(receipt.space.id, "storage$created")
        let preceding = await transport.requests
        XCTAssertEqual(preceding.count, 3)
      }, requireCurrent: {})
    XCTAssertEqual(result.space.id, "storage$created")
    XCTAssertEqual(result.space.rootItemID, result.space.id)
    let requests = await transport.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST", "POST"])
    XCTAssertEqual(
      requests.compactMap { $0.url?.path },
      [
        "/install/graph/v1.0/me", "/install/api/v0/settings/permissions-list",
        "/install/graph/v1.0/drives",
      ])
    XCTAssertTrue(requests.allSatisfy { $0.url?.query == nil })
    let capability = try JSONDecoder().decode(
      [String: String].self, from: XCTUnwrap(requests[1].httpBody))
    let payload = try JSONDecoder().decode(
      [String: String].self, from: XCTUnwrap(requests[2].httpBody))
    XCTAssertEqual(capability, ["account_uuid": "server-user"])
    XCTAssertEqual(payload, ["name": "Project Earth"])
  }

  func testOwnPermissionDoesNotAuthorizeAndInvalidNameDoesNotDispatch() async throws {
    let transport = ProjectSpaceCreationTransport([
      Self.me, Reply(200, #"{"permissions":["Drives.Create.own"]}"#),
    ])
    let client = ProjectSpaceCreationClient(account: Self.account, transport: transport)
    do {
      _ = try await client.create(
        name: "Project Earth", credential: Self.credential,
        beforeDispatch: { _ in }, recordAcknowledgement: { _ in }, requireCurrent: {})
      XCTFail("Own scope cannot create a project Space")
    } catch { XCTAssertEqual(error as? ProjectSpaceCreationError, .permissionDenied) }
    do {
      _ = try await client.create(
        name: "Project.Earth", credential: Self.credential,
        beforeDispatch: { _ in XCTFail("Invalid name entered admission") },
        recordAcknowledgement: { _ in XCTFail("Invalid name reached receipt") }, requireCurrent: {})
      XCTFail("Forbidden punctuation must fail before network")
    } catch { XCTAssertEqual(error as? ProjectSpaceCreationError, .invalidName) }
    XCTAssertThrowsError(
      try ProjectSpaceCreationClient.normalizedName(String(repeating: "é", count: 128)))
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 2)
  }

  func testMissingExactDriveReturnsReceiptAndVerificationOnlyReads() async throws {
    let sameName = Self.drive.replacingOccurrences(of: "storage$created", with: "storage$other")
    let transport = ProjectSpaceCreationTransport([
      Self.me, Self.allowed, Reply(201, Self.drive), Self.me,
      Reply(200, "{\"value\":[\(sameName)]}"), Self.me,
      Reply(200, "{\"value\":[\(Self.drive)]}"),
    ])
    let client = ProjectSpaceCreationClient(account: Self.account, transport: transport)
    let receipt = try await client.create(
      name: "Project Earth", credential: Self.credential,
      beforeDispatch: { _ in }, recordAcknowledgement: { _ in }, requireCurrent: {})
    let wrong = try await client.verify(receipt, credential: Self.credential, requireCurrent: {})
    XCTAssertNil(wrong)
    let verified = try await client.verify(receipt, credential: Self.credential, requireCurrent: {})
    XCTAssertEqual(verified?.id, receipt.space.id)
    let requests = await transport.requests
    XCTAssertEqual(requests.suffix(2).map(\.httpMethod), ["GET", "GET"])
    XCTAssertEqual(requests.filter { $0.url?.path == "/install/graph/v1.0/drives" }.count, 1)
  }

  func testWithdrawnAdmissionAfterPermissionDoesNotPostCreate() async throws {
    let transport = ProjectSpaceCreationTransport([Self.me, Self.allowed])
    let client = ProjectSpaceCreationClient(account: Self.account, transport: transport)
    do {
      _ = try await client.create(
        name: "Project Earth", credential: Self.credential,
        beforeDispatch: { _ in XCTFail("Inactive scene entered admission") },
        recordAcknowledgement: { _ in XCTFail("Inactive scene reached receipt") },
        requireCurrent: {
          let requests = await transport.requests
          if requests.count == 2 { throw CancellationError() }
        })
      XCTFail("Admission must be checked after permission reads")
    } catch { XCTAssertTrue(error is CancellationError) }
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 2)
  }

  func testUnavailableJournalPreventsDispatchAndFailedReceiptPersistencePreventsDiscovery()
    async throws
  {
    let denied = ProjectSpaceCreationTransport([Self.me, Self.allowed])
    let unavailable = ProjectSpaceCreationClient(account: Self.account, transport: denied)
    do {
      _ = try await unavailable.create(
        name: "Project Earth", credential: Self.credential,
        beforeDispatch: { _ in throw CancellationError() },
        recordAcknowledgement: { _ in XCTFail("No acknowledgement without dispatch") },
        requireCurrent: {})
      XCTFail("Create proceeded without a pending record")
    } catch { XCTAssertTrue(error is CancellationError) }
    let preflight = await denied.requests
    XCTAssertEqual(preflight.count, 2)

    let acknowledged = ProjectSpaceCreationTransport([
      Self.me, Self.allowed, Reply(201, Self.drive),
    ])
    let client = ProjectSpaceCreationClient(account: Self.account, transport: acknowledged)
    do {
      _ = try await client.create(
        name: "Project Earth", credential: Self.credential,
        beforeDispatch: { _ in }, recordAcknowledgement: { _ in throw CancellationError() },
        requireCurrent: {})
      XCTFail("An acknowledgement that could not be saved requires recovery")
    } catch { XCTAssertEqual(error as? ProjectSpaceCreationError, .outcomeUncertain) }
    let requests = await acknowledged.requests
    XCTAssertEqual(requests.count, 3)
  }

  func testAdmissionEndingAfterStagingProvesNoDispatch() async throws {
    let transport = ProjectSpaceCreationTransport([Self.me, Self.allowed])
    let client = ProjectSpaceCreationClient(account: Self.account, transport: transport)
    let stage = ProjectSpaceCreationTestStage()
    do {
      _ = try await client.create(
        name: "Project Earth", credential: Self.credential,
        beforeDispatch: { _ in await stage.finish() },
        recordAcknowledgement: { _ in XCTFail("No acknowledgement without dispatch") },
        requireCurrent: {
          if await stage.finished { throw CancellationError() }
        })
      XCTFail("Create proceeded after the staged intent lost admission")
    } catch {
      XCTAssertEqual(error as? ProjectSpaceCreationError, .admissionEndedBeforeDispatch)
    }
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 2)
  }

  func testUncertainStatusOrHostileReceiptDoesNotDispatchAgain() async throws {
    let otherRoot = Self.drive.replacingOccurrences(
      of: "https://example.test/install/dav/spaces/", with: "https://elsewhere.test/dav/spaces/")
    let mismatchedRoot = Self.drive.replacingOccurrences(
      of: "\"id\":\"storage$created\",\"webDavUrl", with: "\"id\":\"other\",\"webDavUrl")
    for failure in [
      Reply(500, "{}"), Reply(400, "{}"), Reply(201, otherRoot), Reply(201, mismatchedRoot),
      Reply(201, Self.drive, url: URL(string: "https://elsewhere.test/graph/v1.0/drives")),
    ] {
      let transport = ProjectSpaceCreationTransport([Self.me, Self.allowed, failure])
      let client = ProjectSpaceCreationClient(account: Self.account, transport: transport)
      do {
        _ = try await client.create(
          name: "Project Earth", credential: Self.credential,
          beforeDispatch: { _ in }, recordAcknowledgement: { _ in }, requireCurrent: {})
        XCTFail("An invalid receipt or post-dispatch failure is uncertain")
      } catch { XCTAssertEqual(error as? ProjectSpaceCreationError, .outcomeUncertain) }
      let requests = await transport.requests
      XCTAssertEqual(requests.count, 3)
    }
  }
}

private actor ProjectSpaceCreationTestStage {
  private(set) var finished = false
  func finish() { finished = true }
}
