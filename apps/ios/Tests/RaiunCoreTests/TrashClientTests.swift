import Foundation
import XCTest

@testable import RaiunCore

final class TrashClientTests: XCTestCase {
  func testFreshDiscoveryThenReadOnlyPrefixedStorageRouteWithoutCapabilityGate() async throws {
    let transport = SearchFixtureTransport([
      SearchFixtures.spaces([TrashFixtures.space]),
      TrashFixtures.response([TrashFixtures.selfRow, TrashFixtures.row()]),
    ])
    let listing = try await TrashClient(account: TrashFixtures.account, transport: transport)
      .inventory(in: TrashFixtures.space, credential: TrashFixtures.credential)
    XCTAssertEqual(listing.accountID, TrashFixtures.account.id)
    XCTAssertEqual(listing.space, TrashFixtures.space)
    XCTAssertEqual(listing.entries.first?.id, "trash-id")
    XCTAssertEqual(listing.entries.first?.encryption, .unknown)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
    XCTAssertEqual(requests[0].url?.path, "/install/graph/v1.0/me/drives")
    XCTAssertEqual(requests[1].url?.path, TrashFixtures.bin)
    XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Depth"), "1")
    for request in requests {
      XCTAssertEqual(
        request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-trash-token")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
      XCTAssertNil(request.value(forHTTPHeaderField: "Destination"))
      XCTAssertNil(request.value(forHTTPHeaderField: "Overwrite"))
    }
    let body = try XCTUnwrap(String(data: try XCTUnwrap(requests[1].httpBody), encoding: .utf8))
    XCTAssertTrue(body.contains("<oc:trashbin-original-location/>"))
    XCTAssertTrue(body.contains("<v:integrity-id/>"))
    let bounds = await transport.recordedBounds()
    XCTAssertEqual(bounds.last, 2_097_152)
  }

  func testInvalidCallerScopeSendsNothingAndStaleOrAmbiguousDiscoverySendsNoPropfind() async throws
  {
    let foreign = CloudSpace(
      id: TrashFixtures.space.id, name: "Foreign",
      davRoot: URL(string: "https://foreign.example.test/install/dav/spaces/storage-id")!,
      rootItemID: "root-id")
    let emptyTransport = SearchFixtureTransport([])
    do {
      _ = try await TrashClient(account: TrashFixtures.account, transport: emptyTransport)
        .inventory(in: foreign, credential: TrashFixtures.credential)
      XCTFail("Foreign caller scope accepted")
    } catch is CloudError {}
    let initialRequests = await emptyTransport.recorded()
    XCTAssertTrue(initialRequests.isEmpty)
    let changed = CloudSpace(
      id: TrashFixtures.space.id, name: "Changed", davRoot: TrashFixtures.space.davRoot,
      rootItemID: "changed-root")
    let alias = CloudSpace(
      id: "other-drive", name: "Ambiguous", davRoot: TrashFixtures.space.davRoot,
      rootItemID: "other-root")
    for spaces in [[], [changed], [TrashFixtures.space, alias]] {
      let transport = SearchFixtureTransport([SearchFixtures.spaces(spaces)])
      do {
        _ = try await TrashClient(account: TrashFixtures.account, transport: transport)
          .inventory(in: TrashFixtures.space, credential: TrashFixtures.credential)
        XCTFail("Stale or ambiguous Space accepted")
      } catch let error as TrashInventoryError { XCTAssertEqual(error, .unavailableSpace) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }
  }

  func testUnicodeSpaceIdentityRequiresExactBytesBeforeInventoryRequest() async throws {
    let selected = CloudSpace(
      id: "caf\u{e9}", name: "Selected", davRoot: TrashFixtures.space.davRoot, rootItemID: "root")
    let discovered = CloudSpace(
      id: "cafe\u{301}", name: "Discovered", davRoot: selected.davRoot, rootItemID: "root")
    let transport = SearchFixtureTransport([SearchFixtures.spaces([discovered])])
    do {
      _ = try await TrashClient(account: TrashFixtures.account, transport: transport)
        .inventory(in: selected, credential: TrashFixtures.credential)
      XCTFail("Canonically equivalent but byte-distinct identity accepted")
    } catch let error as TrashInventoryError { XCTAssertEqual(error, .unavailableSpace) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  func testUnsupportedIsDistinctFromAuthRedirectAndServerFailuresWithoutRetry() async throws {
    for status in [302, 401, 403, 404, 405, 500, 501] {
      let transport = SearchFixtureTransport([
        SearchFixtures.spaces([TrashFixtures.space]), HTTPResponse(status: status, body: Data()),
      ])
      do {
        _ = try await TrashClient(account: TrashFixtures.account, transport: transport)
          .inventory(in: TrashFixtures.space, credential: TrashFixtures.credential)
        XCTFail("Failed inventory returned an empty listing")
      } catch let error as TrashInventoryError {
        XCTAssertTrue([404, 405, 501].contains(status))
        XCTAssertEqual(error, .unsupported)
      } catch let error as CloudError {
        XCTAssertFalse([404, 405, 501].contains(status))
        XCTAssertEqual(error, .http(status))
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 2)
    }
  }

  func testCancellationBeforeOrAfterEachRequestNeverPublishesLateInventory() async throws {
    for cancelAt in 0...2 {
      let transport = SearchFixtureTransport(
        [
          SearchFixtures.spaces([TrashFixtures.space]),
          TrashFixtures.response([TrashFixtures.row()]),
        ], cancelAtRequest: cancelAt)
      let task = Task {
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await TrashClient(account: TrashFixtures.account, transport: transport)
          .inventory(in: TrashFixtures.space, credential: TrashFixtures.credential)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled inventory published")
      } catch is CancellationError {}
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
  }

  func testOversizedTransportBodyIsRejectedEvenIfTransportIgnoresBound() async throws {
    let transport = SearchFixtureTransport([
      SearchFixtures.spaces([TrashFixtures.space]),
      HTTPResponse(
        status: 207, body: Data(repeating: 0x20, count: TrashMultistatus.maximumBytes + 1)),
    ])
    do {
      _ = try await TrashClient(account: TrashFixtures.account, transport: transport)
        .inventory(in: TrashFixtures.space, credential: TrashFixtures.credential)
      XCTFail("Oversized inventory accepted")
    } catch let error as CloudError { XCTAssertEqual(error, .responseTooLarge) }
  }
}
