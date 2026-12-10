import Foundation
import XCTest

@testable import RaiunCore

final class FavoritesClientTests: XCTestCase {
  private let fixture = FavoritesFixture()

  func testExplicitFollowAndUnfollowUseFreshIdentityAndOneOpaqueSegment() async throws {
    for favorite in [true, false] {
      let metadata = FavoritesFixtureTransport(fixture.metadata())
      let action = FavoritesFixtureTransport([HTTPResponse(status: 204, body: Data())])
      try await client(metadata, action).setFavorite(
        favorite, for: fixture.item(), in: fixture.space, credential: fixture.credential)
      let reads = await metadata.recorded()
      XCTAssertEqual(reads.map(\.httpMethod), ["GET", "PROPFIND"])
      let requests = await action.recorded()
      XCTAssertEqual(requests.count, 1)
      let request = try XCTUnwrap(requests.first)
      XCTAssertEqual(request.httpMethod, favorite ? "POST" : "DELETE")
      XCTAssertEqual(
        request.url?.absoluteString,
        "https://cloud.example.test/graph/v1.0/me/drive/\(favorite ? "items" : "following")/storage$id!%2Ffolder%20name\(favorite ? "/follow" : "")"
      )
      XCTAssertEqual(request.httpBody, favorite ? Data() : nil)
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
      XCTAssertNil(request.value(forHTTPHeaderField: "If-Match"))
      XCTAssertEqual(request.value(forHTTPHeaderField: "X-Requested-With"), "XMLHttpRequest")
    }
  }

  func testOrdinaryFolderCanBeFollowedAndUnfollowedAfterExactVerification() async throws {
    let folder = fixture.item(
      url: fixture.space.davRoot.appendingPathComponent("Folder", isDirectory: true), folder: true)
    for favorite in [true, false] {
      let metadata = FavoritesFixtureTransport(fixture.metadata(for: folder))
      let action = FavoritesFixtureTransport([HTTPResponse(status: 204, body: Data())])
      try await client(metadata, action).setFavorite(
        favorite, for: folder, in: fixture.space, credential: fixture.credential)
      let reads = await metadata.recorded()
      XCTAssertEqual(reads.map(\.httpMethod), ["GET", "PROPFIND"])
      let requests = await action.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), [favorite ? "POST" : "DELETE"])
    }
  }

  func testAuthorityIsCheckedBeforeReadsImmediatelyBeforeMutationAndAfterAcknowledgement()
    async throws
  {
    for stop in 1...3 {
      let metadata = FavoritesFixtureTransport(fixture.metadata())
      let action = FavoritesFixtureTransport([HTTPResponse(status: 204, body: Data())])
      let authority = FavoriteAuthorityCounter(stop: stop)
      do {
        try await client(metadata, action).setFavorite(
          true, for: fixture.item(), in: fixture.space, credential: fixture.credential,
          requireCurrent: { try await authority.requireCurrent() })
        XCTFail("Withdrawn authority returned success")
      } catch { XCTAssertTrue(error is CancellationError) }
      let reads = await metadata.recorded()
      let writes = await action.recorded()
      XCTAssertEqual(reads.count, stop == 1 ? 0 : 2)
      XCTAssertEqual(writes.count, stop == 3 ? 1 : 0)
    }
  }

  func testUnadmittedAndUnsupportedItemsMakeNoRequest() async throws {
    let targets = [
      fixture.item(folder: true, encrypted: true), fixture.item(encrypted: true),
      fixture.item(etag: nil),
      fixture.item(etag: "W/\"v1\""), fixture.item(url: fixture.space.davRoot),
      fixture.item(url: URL(string: "https://foreign.example.test/dav/spaces/storage/Plan.txt")!),
      fixture.item(url: fixture.server.appendingPathComponent("dav/spaces/other/Plan.txt")),
      fixture.item(url: fixture.space.davRoot.appendingPathComponent("Secret.vault/Plan.txt")),
    ]
    for target in targets {
      let metadata = FavoritesFixtureTransport([])
      let action = FavoritesFixtureTransport([])
      do {
        try await client(metadata, action).setFavorite(
          true, for: target, in: fixture.space, credential: fixture.credential)
        XCTFail("Unsupported item reached the action")
      } catch { XCTAssertTrue(error is CloudError) }
      let reads = await metadata.recorded()
      let writes = await action.recorded()
      XCTAssertTrue(reads.isEmpty)
      XCTAssertTrue(writes.isEmpty)
    }
  }

  func testStaleSpaceIdentityResourceIdentityTypeAndVersionNeverMutate() async throws {
    let responses = [
      fixture.metadata(rootID: "replacement"),
      fixture.metadata(for: fixture.item(id: "replacement")),
      fixture.metadata(for: fixture.item(folder: true)),
      fixture.metadata(for: fixture.item(etag: "\"v2\"")),
      fixture.metadata(for: fixture.item(encrypted: true)),
      fixture.metadata(for: fixture.item(etag: nil)),
    ]
    for (index, response) in responses.enumerated() {
      let metadata = FavoritesFixtureTransport(response)
      let action = FavoritesFixtureTransport([])
      do {
        try await client(metadata, action).setFavorite(
          true, for: fixture.item(), in: fixture.space, credential: fixture.credential)
        XCTFail("Stale item reached the action")
      } catch {
        if index == 3 {
          XCTAssertEqual(error as? FavoritesError, .itemChanged)
        } else {
          XCTAssertTrue(error is SearchHydrationError || error is CloudError)
        }
      }
      let writes = await action.recorded()
      XCTAssertTrue(writes.isEmpty)
    }
  }

  func testEncryptedAncestorIsNotTraversedOrMutated() async throws {
    let parent = fixture.space.davRoot.appendingPathComponent("Secret", isDirectory: true)
    let target = fixture.item(url: parent.appendingPathComponent("Plan.txt"))
    let metadata = FavoritesFixtureTransport([
      fixture.discovery(),
      fixture.listing([
        fixture.row(fixture.space.davRoot, id: "root", folder: true),
        fixture.row(parent, id: "ancestor", folder: true, encrypted: true),
      ]),
    ])
    let action = FavoritesFixtureTransport([])
    do {
      try await client(metadata, action).setFavorite(
        false, for: target, in: fixture.space, credential: fixture.credential)
      XCTFail("Encrypted ancestor was admitted")
    } catch { XCTAssertEqual(error as? SearchHydrationError, .staleResource) }
    let reads = await metadata.recorded()
    let writes = await action.recorded()
    XCTAssertEqual(reads.count, 2)
    XCTAssertTrue(writes.isEmpty)
  }

  func testCancellationAtEachBoundaryNeverReturnsSuccessOrRetries() async throws {
    for cancelledAt in 0...3 {
      let metadata = FavoritesFixtureTransport(fixture.metadata(), cancelAtRequest: cancelledAt)
      let action = FavoritesFixtureTransport(
        [HTTPResponse(status: 204, body: Data())], cancelAtRequest: cancelledAt == 3 ? 1 : nil)
      let client = client(metadata, action)
      let target = fixture.item()
      let space = fixture.space
      let credential = fixture.credential
      let task = Task {
        if cancelledAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        try await client.setFavorite(true, for: target, in: space, credential: credential)
      }
      do {
        try await task.value
        XCTFail("Cancelled action succeeded")
      } catch { XCTAssertTrue(error is CancellationError) }
      let reads = await metadata.recorded()
      let writes = await action.recorded()
      XCTAssertEqual(reads.count, min(cancelledAt, 2))
      XCTAssertEqual(writes.count, cancelledAt == 3 ? 1 : 0)
    }
  }

  func testHttpAndSizeFailuresAreNotAcknowledgedOrRetried() async throws {
    for status in [302, 401, 403, 404, 500] {
      let action = FavoritesFixtureTransport([HTTPResponse(status: status, body: Data())])
      do {
        try await client(FavoritesFixtureTransport(fixture.metadata()), action).setFavorite(
          false, for: fixture.item(), in: fixture.space, credential: fixture.credential)
        XCTFail("Failed action was acknowledged")
      } catch { XCTAssertEqual(error as? CloudError, .http(status)) }
      let writes = await action.recorded()
      XCTAssertEqual(writes.count, 1)
    }
    let action = FavoritesFixtureTransport([
      HTTPResponse(status: 200, body: Data(repeating: 65, count: 65_537))
    ])
    do {
      try await client(FavoritesFixtureTransport(fixture.metadata()), action).setFavorite(
        true, for: fixture.item(), in: fixture.space, credential: fixture.credential)
      XCTFail("Oversized acknowledgement accepted")
    } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
  }

  func testActionTransportErrorIsRedactedAndCancelledURLErrorStaysCancellation() async throws {
    for code in [URLError.Code.badServerResponse, .cancelled] {
      let action = FavoritesFixtureTransport(
        [],
        failure: URLError(
          code,
          userInfo: [NSURLErrorFailingURLStringErrorKey: "https://private.example.test/secret"]))
      do {
        try await client(FavoritesFixtureTransport(fixture.metadata()), action).setFavorite(
          true, for: fixture.item(), in: fixture.space, credential: fixture.credential)
        XCTFail("Failed action succeeded")
      } catch {
        if code == .cancelled {
          XCTAssertTrue(error is CancellationError)
        } else {
          XCTAssertEqual(error as? CloudError, .network)
        }
      }
      let writes = await action.recorded()
      XCTAssertEqual(writes.count, 1)
    }
  }

  private func client(_ metadata: FavoritesFixtureTransport, _ action: FavoritesFixtureTransport)
    -> FavoritesClient
  {
    FavoritesClient(account: fixture.account, metadataTransport: metadata, actionTransport: action)
  }
}

private actor FavoriteAuthorityCounter {
  let stop: Int
  private var count = 0
  init(stop: Int) { self.stop = stop }
  func requireCurrent() throws {
    count += 1
    if count == stop { throw CancellationError() }
  }
}
