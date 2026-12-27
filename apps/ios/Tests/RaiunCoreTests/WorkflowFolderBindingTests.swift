import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class WorkflowFolderBindingTests: XCTestCase {
  func testRoundTripPreservesIndependentAccountAndRoleBinding() throws {
    let inbox = try Fixture.binding()
    let documents = try Fixture.binding(role: .documents)
    let restored = try JSONDecoder().decode(
      WorkflowFolderBinding.self, from: JSONEncoder().encode(inbox))
    try restored.validate(for: Fixture.account, role: .inbox)
    XCTAssertEqual(restored.id, inbox.id)
    XCTAssertEqual(restored.folder, inbox.folder)
    XCTAssertEqual(restored.folderID, inbox.folderID)
    XCTAssertNotEqual(restored.id, documents.id)
    XCTAssertThrowsError(try restored.validate(for: Fixture.account, role: .documents))
    XCTAssertThrowsError(
      try restored.validate(
        for: CloudAccount(
          id: "another-account", server: Fixture.account.server, displayName: "Other"),
        role: .inbox))
    XCTAssertThrowsError(
      try restored.validate(
        for: CloudAccount(
          id: Fixture.account.id, server: URL(string: "https://other.example.test")!,
          displayName: "Other"), role: .inbox))
  }

  func testRejectsForeignPathsVaultsAndUnknownSpaceTypesBeforeAnyNetwork() throws {
    for folder in [
      URL(string: "https://other.example.test/dav/spaces/project/Incoming")!,
      Fixture.account.server.appendingPathComponent("dav/spaces/other/Incoming"),
      Fixture.space.davRoot.appendingPathComponent("Protected.vault/Incoming"),
      Fixture.space.davRoot.appendingPathComponent("Incoming").appending(queryItems: [
        URLQueryItem(name: "redirect", value: "1")
      ]),
    ] {
      XCTAssertThrowsError(try Fixture.binding(folder: folder))
    }
    let unclassified = CloudSpace(
      id: Fixture.space.id, name: Fixture.space.name, davRoot: Fixture.space.davRoot,
      rootItemID: Fixture.space.rootItemID)
    XCTAssertThrowsError(try Fixture.binding(space: unclassified))
  }

  func testReadsExactBoundFolderAndBuildsOrdinaryBrowserRoute() async throws {
    let transport = FixtureTransport()
    let client = OpenCloudClient(account: Fixture.account, transport: transport)
    let folder = try await client.verifyWorkflowFolder(
      Fixture.binding(), credential: Fixture.credential, includeChildren: true, requireCurrent: {})
    XCTAssertEqual(folder.breadcrumbs.map(\.itemID), ["root", "parent", "folder"])
    XCTAssertEqual(folder.breadcrumbs.map(\.name), ["Work", "Review", "Incoming"])
    XCTAssertEqual(folder.breadcrumbs.last?.url, Fixture.folder)
    XCTAssertEqual(folder.children?.map(\.id), ["example"])
    let requests = await transport.requests
    XCTAssertEqual(
      requests.map(\.httpMethod), ["GET", "PROPFIND", "PROPFIND", "PROPFIND", "PROPFIND"])
    XCTAssertEqual(
      Array(requests.dropFirst().compactMap(\.url)),
      [Fixture.space.davRoot, Fixture.parent, Fixture.folder, Fixture.folder])
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "1")
  }

  func testRootFolderIsAdmittedOnlyWithCurrentIdentityAndCreationPermission() async throws {
    let transport = FixtureTransport()
    let verified = try await OpenCloudClient(account: Fixture.account, transport: transport)
      .verifyWorkflowFolder(
        Fixture.binding(folder: Fixture.space.davRoot, folderID: Fixture.space.rootItemID),
        credential: Fixture.credential, requireCurrent: {})
    XCTAssertEqual(verified.breadcrumbs.map(\.itemID), [Fixture.space.rootItemID])
    XCTAssertNil(verified.children)
    let requests = await transport.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
  }

  func testReadOnlyDocumentsCanBeOpenedButInboxStillNeedsCreationPermission() async throws {
    let transport = FixtureTransport(.readOnly)
    let client = OpenCloudClient(account: Fixture.account, transport: transport)
    let documents = try await client.verifyWorkflowFolder(
      Fixture.binding(role: .documents), credential: Fixture.credential, includeChildren: true,
      requireCurrent: {})
    XCTAssertEqual(documents.children?.map(\.id), ["example"])
    XCTAssertThrowsError(
      try WorkflowScanUpload(
        binding: Fixture.binding(role: .documents), name: "Scan.pdf", account: Fixture.account))
  }

  func testNoAlternateFolderReadAfterReplacementRevocationOrVaultProofFailure() async throws {
    for scenario: FixtureTransport.Scenario in [
      .changedSpace, .duplicateSpaceID, .changedKind, .protectedParent, .replaced, .readOnly,
      .noPermissions, .redirected, .revoked, .changedAfterProof,
    ] {
      let transport = FixtureTransport(scenario)
      let client = OpenCloudClient(account: Fixture.account, transport: transport)
      do {
        _ = try await client.verifyWorkflowFolder(
          Fixture.binding(), credential: Fixture.credential, includeChildren: true,
          requireCurrent: {})
        XCTFail("Invalid binding was accepted for \(scenario)")
      } catch {
        if scenario == .readOnly || scenario == .noPermissions {
          XCTAssertEqual(error as? WorkflowFolderError, .notWritable)
        }
      }
      let requests = await transport.requests
      XCTAssertTrue(requests.allSatisfy { ["GET", "PROPFIND"].contains($0.httpMethod) })
      XCTAssertTrue(
        requests.dropFirst().allSatisfy {
          [Fixture.space.davRoot, Fixture.parent, Fixture.folder].contains($0.url)
        })
      if scenario != .changedAfterProof {
        XCTAssertFalse(requests.contains { $0.value(forHTTPHeaderField: "Depth") == "1" })
      }
    }
  }

  func testRevokedLocalAdmissionDropsInFlightResponseWithoutAnotherRead() async throws {
    let transport = FixtureTransport()
    let client = OpenCloudClient(account: Fixture.account, transport: transport)
    do {
      _ = try await client.verifyWorkflowFolder(
        Fixture.binding(), credential: Fixture.credential, includeChildren: true,
        requireCurrent: {
          if !(await transport.requests.isEmpty) { throw CancellationError() }
        })
      XCTFail("An interrupted Workflow request produced a browser route")
    } catch is CancellationError {
      let requests = await transport.requests
      XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }
  }
}

private enum Fixture {
  static let account = SearchFixtures.account
  static let credential = SearchFixtures.credential
  static let space = CloudSpace(
    id: "space", name: "Work", davRoot: account.server.appendingPathComponent("dav/spaces/project"),
    rootItemID: "root", isProject: true)
  static let parent = space.davRoot.appendingPathComponent("Review")
  static let folder = parent.appendingPathComponent("Incoming")

  static func binding(
    role: WorkflowFolderBinding.Role = .inbox, space: CloudSpace = Self.space,
    folder: URL = Self.folder, folderID: String = "folder"
  ) throws -> WorkflowFolderBinding {
    try WorkflowFolderBinding(
      role: role, account: account, space: space, folder: folder, folderID: folderID)
  }
}

private actor FixtureTransport: HTTPTransport {
  enum Scenario {
    case current, changedSpace, duplicateSpaceID, changedKind, protectedParent, replaced
    case readOnly, noPermissions, redirected, revoked, changedAfterProof
  }

  private let scenario: Scenario
  private(set) var requests: [URLRequest] = []

  init(_ scenario: Scenario = .current) { self.scenario = scenario }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    let url = try XCTUnwrap(request.url)
    switch request.httpMethod {
    case "GET":
      let root = [
        "id": scenario == .changedSpace ? "replacement-root" : Fixture.space.rootItemID,
        "webDavUrl": Fixture.space.davRoot.absoluteString,
      ]
      let drive: [String: Any] = [
        "id": Fixture.space.id, "name": Fixture.space.name,
        "driveType": scenario == .changedKind ? "personal" : "project", "root": root,
      ]
      var drives = [drive]
      if scenario == .duplicateSpaceID {
        var duplicate = drive
        duplicate["root"] = [
          "id": "another-root",
          "webDavUrl": Fixture.account.server.appendingPathComponent("dav/spaces/another")
            .absoluteString,
        ]
        drives.append(duplicate)
      }
      return HTTPResponse(
        status: 200, body: try JSONSerialization.data(withJSONObject: ["value": drives]), url: url)
    case "PROPFIND": return try listing(request, url: url)
    default: throw CloudError.invalidResponse
    }
  }

  private func listing(_ request: URLRequest, url: URL) throws -> HTTPResponse {
    let childListing = request.value(forHTTPHeaderField: "Depth") == "1"
    let id: String
    switch url {
    case Fixture.space.davRoot: id = "root"
    case Fixture.parent: id = "parent"
    case Fixture.folder:
      if scenario == .revoked { return HTTPResponse(status: 403, body: Data(), url: url) }
      id =
        scenario == .replaced || (childListing && scenario == .changedAfterProof)
        ? "replacement" : "folder"
    default: throw CloudError.invalidResponse
    }
    let permissions =
      switch scenario {
      case .readOnly: "<oc:permissions>R</oc:permissions>"
      case .noPermissions: ""
      default: "<oc:permissions>RDNVCK</oc:permissions>"
      }
    let row = SearchFixtures.row(
      url.absoluteString, id: id, folder: true, extra: permissions,
      integrity: scenario == .protectedParent && url == Fixture.parent ? "protected" : "")
    let child = SearchFixtures.row(
      Fixture.folder.appendingPathComponent("Example.pdf").absoluteString, id: "example",
      extra: "<d:getcontentlength>12</d:getcontentlength>", mime: "application/pdf")
    let echo = scenario == .redirected && url == Fixture.folder ? Fixture.parent : url
    return HTTPResponse(
      status: 207, body: SearchFixtures.document(childListing ? [row, child] : [row]), url: echo)
  }
}
