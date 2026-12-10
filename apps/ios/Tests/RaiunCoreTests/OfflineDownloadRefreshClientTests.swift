import Foundation
import XCTest

@testable import RaiunCore

final class OfflineDownloadRefreshClientTests: XCTestCase {
  private actor ScopeFixture {
    private var checks = 0

    func check() throws {
      checks += 1
      if checks == 3 { throw CancellationError() }
    }
  }

  func testExactCurrentFileWithSameStrongVersionIsUnchanged() async throws {
    let record = record()
    let transport = transport(etag: "v1", size: 12)

    let result = try await review(record, transport: transport)

    XCTAssertEqual(result, .unchanged)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
    XCTAssertTrue(requests.allSatisfy { $0.httpMethod != "PUT" && $0.httpMethod != "DELETE" })
  }

  func testExactCurrentFileWithNewStrongVersionReturnsFreshMetadata() async throws {
    let record = record()
    let transport = transport(etag: "v2", size: 24)

    let result = try await review(record, transport: transport)

    guard case .updated(let item, let space) = result else {
      return XCTFail("A changed, exact file should return its fresh metadata.")
    }
    XCTAssertEqual(item.id, record.item.id)
    XCTAssertEqual(item.etag, "\"v2\"")
    XCTAssertEqual(item.size, 24)
    XCTAssertEqual(space.id, record.spaceID)
  }

  func testEqualStrongETagWithDifferentSizeIsRejected() async throws {
    let transport = transport(etag: "v1", size: 24)
    do {
      _ = try await review(record(), transport: transport)
      XCTFail("An inconsistent version and size must not be accepted.")
    } catch {
      XCTAssertEqual(error as? SearchHydrationError, .staleResource)
    }
  }

  func testReplacementMovedOrRenamedItemIsRejected() async throws {
    for itemRow in [
      row(id: "replacement"), row(name: "Renamed.txt"),
      row(path: "/dav/spaces/storage-id/Moved.txt"),
    ] {
      let transport = SearchFixtureTransport([
        SearchFixtures.spaces(),
        SearchFixtures.report([rootRow(), itemRow]),
      ])
      do {
        _ = try await review(record(), transport: transport)
        XCTFail("A replacement or changed displayed identity must be rejected.")
      } catch {
        XCTAssertTrue(error is SearchHydrationError)
      }
    }
  }

  func testScopeWithdrawalAfterDiscoveryStopsBeforeDAVListing() async throws {
    let transport = transport(etag: "v2", size: 24)
    let scope = ScopeFixture()
    do {
      _ = try await OfflineDownloadRefreshClient(account: account, transport: transport).review(
        record(), credential: SearchFixtures.credential, requireCurrent: { try await scope.check() }
      )
      XCTFail("A withdrawn scope must stop the read.")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
  }

  func testMissingOrWeakVersionIsRejectedBeforeNetwork() async throws {
    let invalid = [
      CloudItem(
        id: "file-id", name: "Plan.txt", url: fileURL, isFolder: false, size: 12,
        modifiedAt: nil, etag: nil),
      CloudItem(
        id: "file-id", name: "Plan.txt", url: fileURL, isFolder: false, size: 12,
        modifiedAt: nil, etag: "W/\"v1\""),
    ]
    for item in invalid {
      let transport = SearchFixtureTransport([])
      do {
        _ = try await review(record(item: item), transport: transport)
        XCTFail("A saved copy without a strong version cannot be reviewed.")
      } catch {
        XCTAssertEqual(error as? CloudError, .preconditionRequired)
      }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testFolderAndEncryptedRecordsAreRejectedBeforeNetwork() async throws {
    let invalid = [
      CloudItem(
        id: "file-id", name: "Plan.txt", url: fileURL, isFolder: true, size: 12,
        modifiedAt: nil, etag: "\"v1\""),
      CloudItem(
        id: "file-id", name: "Plan.txt", url: fileURL, isFolder: false, size: 12,
        modifiedAt: nil, etag: "\"v1\"", isEncryptedBoundary: true),
    ]
    for item in invalid {
      let transport = SearchFixtureTransport([])
      do {
        _ = try await review(record(item: item), transport: transport)
        XCTFail("Folders and encrypted resources cannot be refreshed as ordinary files.")
      } catch {
        XCTAssertEqual(error as? SearchHydrationError, .invalidLocator)
      }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  private var account: CloudAccount { SearchFixtures.account }
  private var space: CloudSpace { SearchFixtures.space }
  private var fileURL: URL { space.davRoot.appendingPathComponent("Plan.txt") }

  private func record(item: CloudItem? = nil) -> OfflineRecord {
    OfflineRecord(
      accountID: account.id,
      item: item
        ?? CloudItem(
          id: "file-id", name: "Plan.txt", url: fileURL, isFolder: false, size: 12,
          modifiedAt: nil, etag: "\"v1\""),
      spaceID: space.id)
  }

  private func review(
    _ record: OfflineRecord, transport: SearchFixtureTransport
  ) async throws -> OfflineDownloadRefresh {
    try await OfflineDownloadRefreshClient(account: account, transport: transport).review(
      record, credential: SearchFixtures.credential, requireCurrent: {})
  }

  private func transport(etag: String, size: Int) -> SearchFixtureTransport {
    SearchFixtureTransport([
      SearchFixtures.spaces(),
      SearchFixtures.report([
        rootRow(), row(etag: etag, size: size),
      ]),
    ])
  }

  private func rootRow() -> String {
    SearchFixtures.row(
      "/dav/spaces/storage-id", id: space.rootItemID, folder: true,
      extra: "<d:getcontentlength>0</d:getcontentlength><d:getetag>&quot;root&quot;</d:getetag>")
  }

  private func row(
    path: String = "/dav/spaces/storage-id/Plan.txt", id: String = "file-id",
    name: String = "Plan.txt", etag: String = "v2", size: Int = 24
  ) -> String {
    SearchFixtures.row(
      path, id: id,
      extra:
        "<oc:name>\(name)</oc:name><d:getcontentlength>\(size)</d:getcontentlength><d:getetag>&quot;\(etag)&quot;</d:getetag>"
    )
  }
}
