import Foundation
import XCTest

@testable import RaiunCore

final class FileVersionsClientTests: XCTestCase {
  func testFreshOrdinarySourcePrecedesOnePrefixedMetadataRequestWithoutContentOrWrites()
    async throws
  {
    let transport = SearchFixtureTransport(
      FileVersionsFixtures.metadata() + [
        FileVersionsFixtures.response([FileVersionsFixtures.row("old", size: "0")])
      ])
    let listing = try await client(transport).list(
      for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
      credential: FileVersionsFixtures.credential)
    XCTAssertEqual(listing.accountID, FileVersionsFixtures.account.id)
    XCTAssertEqual(listing.space, FileVersionsFixtures.space)
    XCTAssertEqual(listing.item, FileVersionsFixtures.item())
    XCTAssertEqual(listing.versions.map(\.id), ["old"])
    XCTAssertEqual(listing.versions.first?.size, 0)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "PROPFIND"])
    XCTAssertEqual(requests[0].url?.path, "/install/graph/v1.0/me/drives")
    XCTAssertEqual(requests[1].url, FileVersionsFixtures.space.davRoot)
    XCTAssertEqual(requests[2].url, FileVersionsFixtures.collection)
    XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Depth"), "1")
    let body = try XCTUnwrap(String(data: try XCTUnwrap(requests[2].httpBody), encoding: .utf8))
    for property in ["getlastmodified", "getcontentlength", "resourcetype"] {
      XCTAssertTrue(body.contains("<d:" + property + "/>"))
    }
    for request in requests {
      XCTAssertEqual(
        request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-versions-token")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
      for header in ["Destination", "Overwrite", "If-Match", "If-None-Match", "Range"] {
        XCTAssertNil(request.value(forHTTPHeaderField: header))
      }
    }
    let bounds = await transport.recordedBounds()
    XCTAssertEqual(bounds.last, 2_000_000)
  }

  func testInvalidCapturedFileCannotReachDiscoveryOrMetadata() async throws {
    let space = FileVersionsFixtures.space
    let targets = [
      FileVersionsFixtures.item(id: ".."), FileVersionsFixtures.item(id: "bad/name"),
      FileVersionsFixtures.item(id: "bad%252Fname"), FileVersionsFixtures.item(id: "bad\\name"),
      FileVersionsFixtures.item(id: "line\nbreak"), FileVersionsFixtures.item(folder: true),
      FileVersionsFixtures.item(encrypted: true), FileVersionsFixtures.item(etag: nil),
      FileVersionsFixtures.item(etag: "W/\"v1\""), FileVersionsFixtures.item(size: nil),
      FileVersionsFixtures.item(size: -1), FileVersionsFixtures.item(url: space.davRoot),
      FileVersionsFixtures.item(
        url: URL(string: "https://foreign.example.test/install/dav/spaces/storage-id/Plan.txt")!),
      FileVersionsFixtures.item(
        url: space.davRoot.appendingPathComponent("Private.vault/Plan.txt")),
    ]
    for target in targets {
      let transport = SearchFixtureTransport([])
      do {
        _ = try await client(transport).list(
          for: target, in: space, credential: FileVersionsFixtures.credential)
        XCTFail("Unadmitted captured file reached version history")
      } catch { XCTAssertTrue(error is CloudError) }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testChangedOrAmbiguousSpaceNeverReachesMetadata() async throws {
    let selected = FileVersionsFixtures.space
    let changed = CloudSpace(
      id: selected.id, name: selected.name, davRoot: selected.davRoot, rootItemID: "replaced")
    let alias = CloudSpace(
      id: "another", name: "Alias", davRoot: selected.davRoot, rootItemID: "root")
    for discovered in [[], [changed], [selected, alias]] {
      let transport = SearchFixtureTransport(FileVersionsFixtures.metadata(discovered: discovered))
      do {
        _ = try await client(transport).list(
          for: FileVersionsFixtures.item(), in: selected,
          credential: FileVersionsFixtures.credential)
        XCTFail("Unadmitted fresh Space reached history")
      } catch { XCTAssertTrue(error is SearchHydrationError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
    let unicodeSelected = CloudSpace(
      id: "caf\u{e9}", name: "Selected", davRoot: selected.davRoot, rootItemID: selected.rootItemID)
    let unicodeDiscovered = CloudSpace(
      id: "cafe\u{301}", name: "Discovered", davRoot: selected.davRoot,
      rootItemID: selected.rootItemID)
    let transport = SearchFixtureTransport(
      FileVersionsFixtures.metadata(discovered: [unicodeDiscovered]))
    do {
      _ = try await client(transport).list(
        for: FileVersionsFixtures.item(), in: unicodeSelected,
        credential: FileVersionsFixtures.credential)
      XCTFail("A byte-distinct Space alias reached metadata")
    } catch { XCTAssertTrue(error is SearchHydrationError) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  func testChangedSourceVersionSizeKindEncryptionAndExactIdentityNeverReachHistory() async throws {
    let captured = FileVersionsFixtures.item(id: "caf\u{e9}")
    let changed = [
      FileVersionsFixtures.item(id: "cafe\u{301}"),
      FileVersionsFixtures.item(id: captured.id, etag: "\"v2\""),
      FileVersionsFixtures.item(id: captured.id, etag: nil),
      FileVersionsFixtures.item(id: captured.id, etag: "W/\"v1\""),
      FileVersionsFixtures.item(id: captured.id, size: 13),
      FileVersionsFixtures.item(id: captured.id, folder: true),
      FileVersionsFixtures.item(id: captured.id, encrypted: true),
    ]
    for item in changed {
      let transport = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
      do {
        _ = try await client(transport).list(
          for: captured, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential
        )
        XCTFail("Changed file reached its version collection")
      } catch { XCTAssertTrue(error is CloudError || error is SearchHydrationError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 2)
    }
  }

  func testOrdinaryAncestorMustBeFreshAndEncryptedAncestorIsNotTraversed() async throws {
    let space = FileVersionsFixtures.space
    let folder = space.davRoot.appendingPathComponent("Folder", isDirectory: true)
    let target = FileVersionsFixtures.item(url: folder.appendingPathComponent("Plan.txt"))
    for encrypted in [false, true] {
      let parent = CloudItem(
        id: "folder", name: "Folder", url: folder, isFolder: true,
        size: nil, modifiedAt: nil, etag: nil, isEncryptedBoundary: encrypted)
      let root = CloudItem(
        id: "root", name: "storage-id", url: space.davRoot, isFolder: true, size: nil,
        modifiedAt: nil, etag: nil)
      let transport = SearchFixtureTransport([
        SearchFixtures.spaces([space]),
        SearchFixtures.report([
          FileVersionsFixtures.sourceRow(root), FileVersionsFixtures.sourceRow(parent),
        ]),
        SearchFixtures.report([
          FileVersionsFixtures.sourceRow(parent), FileVersionsFixtures.sourceRow(target),
        ]),
        FileVersionsFixtures.response([]),
      ])
      do {
        let listing = try await client(transport).list(
          for: target, in: space, credential: FileVersionsFixtures.credential)
        XCTAssertFalse(encrypted)
        XCTAssertTrue(listing.versions.isEmpty)
      } catch {
        XCTAssertTrue(encrypted)
        XCTAssertTrue(error is SearchHydrationError)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, encrypted ? 2 : 4)
    }
  }

  func testNon207ResponsesAndContentRangeAreNeverEmptySuccessOrRetried() async throws {
    for status in [200, 204, 206, 302, 401, 403, 404, 405, 500, 501] {
      let transport = SearchFixtureTransport(
        FileVersionsFixtures.metadata() + [HTTPResponse(status: status, body: Data())])
      do {
        _ = try await client(transport).list(
          for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
        XCTFail("Failed history returned empty success")
      } catch let error as FileVersionsError {
        XCTAssertTrue([404, 405, 501].contains(status))
        XCTAssertEqual(error, .unavailable)
      } catch let error as CloudError { XCTAssertEqual(error, .http(status)) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 3)
    }
    let transport = SearchFixtureTransport(
      FileVersionsFixtures.metadata() + [
        HTTPResponse(status: 207, body: Data(), contentRange: "bytes 0-0/2")
      ])
    do {
      _ = try await client(transport).list(
        for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
        credential: FileVersionsFixtures.credential)
      XCTFail("Partial history accepted")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
  }

  func testCancellationAcrossEveryRequestStopsBeforePublishingMetadata() async throws {
    for cancelledAt in 0...3 {
      let transport = SearchFixtureTransport(
        FileVersionsFixtures.metadata() + [FileVersionsFixtures.response([])],
        cancelAtRequest: cancelledAt)
      let client = client(transport)
      let task = Task {
        if cancelledAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await client.list(
          for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled history published")
      } catch is CancellationError {}
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, cancelledAt)
    }
  }

  func testTransportCannotBypassHistoryByteBound() async throws {
    let transport = SearchFixtureTransport(
      FileVersionsFixtures.metadata() + [
        HTTPResponse(status: 207, body: Data(repeating: 32, count: 2_000_001))
      ])
    do {
      _ = try await client(transport).list(
        for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
        credential: FileVersionsFixtures.credential)
      XCTFail("Oversized transport response accepted")
    } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
  }

  private func client(_ transport: SearchFixtureTransport) -> FileVersionsClient {
    FileVersionsClient(account: FileVersionsFixtures.account, transport: transport)
  }
}
