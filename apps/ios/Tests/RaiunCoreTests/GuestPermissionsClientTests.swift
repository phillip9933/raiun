import Foundation
import XCTest

@testable import RaiunCore

private actor GuestInventoryTransport: HTTPTransport {
  private var replies: [HTTPResponse]
  private var requests: [URLRequest] = []
  private var limits: [Int] = []
  private let cancelAt: Int?

  init(_ replies: [HTTPResponse], cancelAt: Int? = nil) {
    self.replies = replies
    self.cancelAt = cancelAt
  }
  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    limits.append(maximumResponseBytes)
    if requests.count == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
    guard !replies.isEmpty else { throw CloudError.network }
    return replies.removeFirst()
  }
  func recorded() -> ([URLRequest], [Int]) { (requests, limits) }
}

final class GuestPermissionsClientTests: XCTestCase {
  func testFreshFileAndFolderUseGraphDriveAndDAVIdentityWithSingleSegmentEncoding() async throws {
    for folder in [false, true] {
      let item = Self.item(folder: folder)
      let transport = GuestInventoryTransport(
        Self.metadata(item) + [
          GuestPermissionsFixtures.response(rows: [GuestPermissionsFixtures.guest()])
        ])
      let result = try await client(transport).list(
        for: item, in: Self.space, credential: Self.credential)
      XCTAssertEqual(result.accountID, Self.account.id)
      XCTAssertEqual(result.server, Self.account.server)
      XCTAssertEqual(result.space.id, Self.space.id)
      XCTAssertEqual(result.item.id, item.id)
      XCTAssertEqual(result.item.isFolder, folder)
      XCTAssertEqual(result.item.etag, "\"current\"")
      XCTAssertEqual(result.guests.count, 1)
      let (requests, limits) = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND", "GET"])
      let last = try XCTUnwrap(requests.last)
      XCTAssertEqual(
        last.url?.absoluteString,
        "https://guest.example.test/install/graph/v1beta1/drives/drive%2Fa%3Fb%23c/items/item%2F%252e%2F%C3%BC/permissions"
      )
      XCTAssertNil(last.httpBody)
      XCTAssertFalse(last.httpShouldHandleCookies)
      XCTAssertEqual(last.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
      XCTAssertEqual(last.value(forHTTPHeaderField: "Accept"), "application/json")
      XCTAssertEqual(limits.last, 2 * 1_024 * 1_024)
      // The exception is confined to the guest route; normal transport remains strict.
      XCTAssertThrowsError(try EndpointPolicy.validate(try XCTUnwrap(last.url)))
      XCTAssertNoThrow(try GuestPermissionsEndpoint.admit(last, server: Self.account.server))
    }
  }

  func testMissingMalformedOrDisabledGuestAdvertisementStopsBeforeTargetDiscovery() async throws {
    let advertisements: [[String: Any]] = [
      ["api_enabled": true], ["api_enabled": true, "guest_links": ["enabled": "true"]],
      ["api_enabled": true, "guest_links": ["enabled": false]],
      ["api_enabled": false, "guest_links": ["enabled": true]],
    ]
    for sharing in advertisements {
      let transport = GuestInventoryTransport([ItemSharingFixtures.capability(sharing)])
      do {
        _ = try await client(transport).list(
          for: Self.item(), in: Self.space, credential: Self.credential)
        XCTFail("Guest support must be explicitly advertised with ordinary sharing enabled")
      } catch { XCTAssertEqual(error as? ItemSharingError, .unsupported) }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testForeignRootEncryptedAndRootIdentityInputsCannotRequestCapabilities() async throws {
    let inputs = [
      Self.item(
        url: URL(string: "https://foreign.example.test/install/dav/spaces/storage/Plan.txt")!),
      Self.item(url: Self.space.davRoot, folder: true), Self.item(encrypted: true),
      Self.item(url: Self.space.davRoot.appendingPathComponent("Secret.vault/Plan.txt")),
      Self.item(id: Self.space.rootItemID), Self.item(id: ".."),
    ]
    for item in inputs {
      let transport = GuestInventoryTransport([])
      do {
        _ = try await client(transport).list(for: item, in: Self.space, credential: Self.credential)
        XCTFail("Invalid provenance reached discovery")
      } catch { XCTAssertTrue(error is CloudError) }
      let (requests, _) = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testStaleSpaceReplacementKindAndEncryptedAncestorNeverFetchPermissions() async throws {
    let item = Self.item()
    let movedRoot = CloudSpace(
      id: Self.space.id, name: "Personal",
      davRoot: Self.account.server.appendingPathComponent("dav/spaces/replaced"),
      rootItemID: "different-root")
    let nested = Self.item(url: Self.space.davRoot.appendingPathComponent("Private/Plan.txt"))
    let cases: [(CloudItem, [HTTPResponse])] = [
      (item, [Self.capability, SearchFixtures.spaces([movedRoot])]),
      (item, Self.metadata(Self.item(id: "replacement"))),
      (item, Self.metadata(Self.item(folder: true))),
      (item, Self.metadata(Self.item(encrypted: true))),
      (
        nested,
        [
          Self.capability, SearchFixtures.spaces([Self.space]),
          ItemSharingFixtures.listing([
            ItemSharingFixtures.row(Self.space.davRoot, id: "root", folder: true),
            ItemSharingFixtures.row(
              Self.space.davRoot.appendingPathComponent("Private"), id: "ancestor", folder: true,
              encrypted: true),
          ]),
        ]
      ),
    ]
    for (target, replies) in cases {
      let transport = GuestInventoryTransport(replies)
      do {
        _ = try await client(transport).list(
          for: target, in: Self.space, credential: Self.credential)
        XCTFail("Unverified item reached permissions")
      } catch { XCTAssertTrue(error is SearchHydrationError || error is CloudError) }
      let (requests, _) = await transport.recorded()
      XCTAssertFalse(requests.contains { $0.url?.path.hasSuffix("/permissions") == true })
    }
  }

  func testEveryCancellationBoundaryRefusesInventoryWithoutRetries() async throws {
    let item = Self.item()
    let space = Self.space
    let credential = Self.credential
    for cancelAt in 0...4 {
      let transport = GuestInventoryTransport(
        Self.metadata(item) + [GuestPermissionsFixtures.response()], cancelAt: cancelAt)
      let client = client(transport)
      let task = Task { @Sendable in
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await client.list(for: item, in: space, credential: credential)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled inventory returned metadata")
      } catch { XCTAssertTrue(error is CancellationError) }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
  }

  func testFailedPermissionReadIsRedactedNotRetriedAndCannotReturnPartialInventory() async throws {
    for response in [
      HTTPResponse(status: 302, body: Data("private-token".utf8)),
      HTTPResponse(status: 403, body: Data("private-token".utf8)),
      HTTPResponse(
        status: 200, body: Data(repeating: 32, count: GuestPermissionsParser.maximumBytes + 1)),
      GuestPermissionsFixtures.json([
        GuestPermissionsFixtures.roleKey: GuestPermissionsFixtures.roles,
        "@odata.nextLink": "https://private.invalid/token",
      ]),
    ] {
      let transport = GuestInventoryTransport(Self.metadata(Self.item()) + [response])
      do {
        _ = try await client(transport).list(
          for: Self.item(), in: Self.space, credential: Self.credential)
        XCTFail("Incomplete inventory became success")
      } catch {
        XCTAssertTrue(error is CloudError)
        XCTAssertFalse(String(describing: error).contains("private-token"))
        XCTAssertFalse(String(describing: error).contains("private.invalid"))
      }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, 4)
    }
  }

  private func client(_ transport: GuestInventoryTransport) -> GuestPermissionsClient {
    GuestPermissionsClient(
      account: Self.account, transport: transport, permissionsTransport: transport)
  }
  private static let account = CloudAccount(
    id: "guest-account", server: URL(string: "https://guest.example.test/install")!,
    displayName: "Synthetic")
  private static let space = CloudSpace(
    id: "drive/a?b#c", name: "Personal",
    davRoot: account.server.appendingPathComponent("dav/spaces/storage"), rootItemID: "root")
  private static let credential = AccessCredential.bearer("synthetic-token")
  private static var capability: HTTPResponse {
    ItemSharingFixtures.capability(["api_enabled": true, "guest_links": ["enabled": true]])
  }
  private static func item(
    url: URL? = nil, id: String = "item/%2e/ü", folder: Bool = false, encrypted: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: id, name: "Plan.txt", url: url ?? space.davRoot.appendingPathComponent("Plan.txt"),
      isFolder: folder, size: 12, modifiedAt: nil, etag: "\"old\"", isEncryptedBoundary: encrypted)
  }
  private static func metadata(_ current: CloudItem) -> [HTTPResponse] {
    [
      capability, SearchFixtures.spaces([space]),
      ItemSharingFixtures.listing([
        ItemSharingFixtures.row(space.davRoot, id: space.rootItemID, folder: true),
        ItemSharingFixtures.row(
          current.url, id: current.id, name: current.name, folder: current.isFolder,
          encrypted: current.isEncryptedBoundary),
      ]),
    ]
  }
}
