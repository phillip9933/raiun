import Foundation
import XCTest

@testable import RaiunCore

final class CheckedDownloadTests: XCTestCase {
  private let fixture = FavoritesFixture()

  func testCloudPosterPolicyCoversDiscoveryListingAndConditionalGET() async throws {
    let transport = FavoritesFixtureTransport(fixture.metadata())
    let client = OpenCloudClient(
      account: fixture.account, transport: transport, networkPolicy: .unmeteredUnconstrained)
    let request = try await client.checkedDownloadRequest(
      for: fixture.item(), in: fixture.space, credential: fixture.credential)
    let metadata = await transport.recorded()
    XCTAssertEqual(metadata.map(\.httpMethod), ["GET", "PROPFIND"])
    for step in metadata + [request] {
      XCTAssertFalse(step.allowsCellularAccess)
      #if canImport(Darwin)
        XCTAssertFalse(step.allowsExpensiveNetworkAccess)
        XCTAssertFalse(step.allowsConstrainedNetworkAccess)
      #endif
    }
  }

  func testReturnsConditionalIdentityGETOnlyAfterFreshOrdinaryLocationCheck() async throws {
    let transport = FavoritesFixtureTransport(fixture.metadata())
    let client = OpenCloudClient(account: fixture.account, transport: transport)
    let item = fixture.item()
    let request = try await client.checkedDownloadRequest(
      for: item, in: fixture.space, credential: fixture.credential)
    XCTAssertEqual(request.url, item.url)
    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), item.etag)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
    XCTAssertNil(request.value(forHTTPHeaderField: "Range"))
    XCTAssertNil(request.httpBody)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
    XCTAssertTrue(requests.allSatisfy { $0.url != item.url || $0.httpMethod == "PROPFIND" })
  }

  func testFolderEncryptedForeignRootAndUnknownMetadataRefuseBeforeDiscovery() async throws {
    let item = fixture.item()
    let targets = [
      fixture.item(folder: true), fixture.item(encrypted: true), fixture.item(etag: nil),
      fixture.item(etag: "W/\"v1\""), fixture.item(id: " "), fixture.item(id: "line\nbreak"),
      fixture.item(url: fixture.space.davRoot),
      fixture.item(url: URL(string: "https://other.example.test/dav/spaces/storage/Plan.txt")!),
      fixture.item(url: fixture.space.davRoot.appendingPathComponent("Private.vault/Plan.txt")),
      replacing(item, size: nil), replacing(item, size: -1),
    ]
    for target in targets {
      let transport = FavoritesFixtureTransport([])
      do {
        _ = try await OpenCloudClient(account: fixture.account, transport: transport)
          .checkedDownloadRequest(for: target, in: fixture.space, credential: fixture.credential)
        XCTFail("Unadmitted preview metadata reached discovery")
      } catch { XCTAssertTrue(error is CloudError) }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testChangedResourceTypeVersionOrLengthNeverReturnsDownloadRequest() async throws {
    let target = fixture.item()
    let changedLength = fixture.metadata().map { response in
      HTTPResponse(
        status: response.status,
        body: Data(
          String(decoding: response.body, as: UTF8.self)
            .replacingOccurrences(of: "<d:getcontentlength>12", with: "<d:getcontentlength>13").utf8
        ))
    }
    let absentLength = fixture.metadata().map { response in
      HTTPResponse(
        status: response.status,
        body: Data(
          String(decoding: response.body, as: UTF8.self)
            .replacingOccurrences(of: "<d:getcontentlength>12</d:getcontentlength>", with: "").utf8)
      )
    }
    for replies in [
      fixture.metadata(for: fixture.item(id: "replacement")),
      fixture.metadata(for: fixture.item(folder: true)),
      fixture.metadata(for: fixture.item(etag: "\"changed\"")),
      fixture.metadata(for: fixture.item(etag: nil)), changedLength, absentLength,
    ] {
      let transport = FavoritesFixtureTransport(replies)
      do {
        _ = try await OpenCloudClient(account: fixture.account, transport: transport)
          .checkedDownloadRequest(for: target, in: fixture.space, credential: fixture.credential)
        XCTFail("Changed captured file received a download request")
      } catch { XCTAssertTrue(error is CloudError || error is SearchHydrationError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
    }
  }

  func testChangedSpaceRootStopsBeforeAnyDAVListing() async throws {
    let transport = FavoritesFixtureTransport([fixture.discovery(rootID: "new-root")])
    do {
      _ = try await OpenCloudClient(account: fixture.account, transport: transport)
        .checkedDownloadRequest(
          for: fixture.item(), in: fixture.space, credential: fixture.credential)
      XCTFail("A replaced Space root received a download request")
    } catch { XCTAssertEqual(error as? SearchHydrationError, .invalidLocator) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  func testEncryptedAncestorAndMissingPathNeverReturnDownloadRequest() async throws {
    let parent = fixture.space.davRoot.appendingPathComponent("Private", isDirectory: true)
    let target = fixture.item(url: parent.appendingPathComponent("Plan.txt"))
    for contents in [[], [fixture.row(parent, id: "ancestor", folder: true, encrypted: true)]] {
      let transport = FavoritesFixtureTransport([
        fixture.discovery(),
        fixture.listing([fixture.row(fixture.space.davRoot, id: "root", folder: true)] + contents),
      ])
      do {
        _ = try await OpenCloudClient(account: fixture.account, transport: transport)
          .checkedDownloadRequest(for: target, in: fixture.space, credential: fixture.credential)
        XCTFail("A missing/encrypted ancestor received a download request")
      } catch { XCTAssertEqual(error as? SearchHydrationError, .staleResource) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 2)
    }
  }

  func testOpaqueResourceIdentityCannotMergeUnicodeSpellings() async throws {
    let target = fixture.item(id: "caf\u{e9}")
    let transport = FavoritesFixtureTransport(
      fixture.metadata(for: fixture.item(id: "cafe\u{301}")))
    do {
      _ = try await OpenCloudClient(account: fixture.account, transport: transport)
        .checkedDownloadRequest(for: target, in: fixture.space, credential: fixture.credential)
      XCTFail("A byte-different resource identity received a download request")
    } catch { XCTAssertEqual(error as? SearchHydrationError, .staleResource) }
  }

  func testCancellationBeforeAndAfterEachAncestorPhaseStopsWithoutGETOrRetry() async throws {
    let parent = fixture.space.davRoot.appendingPathComponent("Folder", isDirectory: true)
    let target = fixture.item(url: parent.appendingPathComponent("Plan.txt"))
    for cancelledAt in 0...3 {
      let transport = FavoritesFixtureTransport(
        [
          fixture.discovery(),
          fixture.listing([
            fixture.row(fixture.space.davRoot, id: "root", folder: true),
            fixture.row(parent, id: "folder", folder: true),
          ]),
          fixture.listing([
            fixture.row(parent, id: "folder", folder: true), fixture.row(target.url, id: target.id),
          ]),
        ], cancelAtRequest: cancelledAt)
      let client = OpenCloudClient(account: fixture.account, transport: transport)
      let space = fixture.space
      let credential = fixture.credential
      let task = Task {
        if cancelledAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await client.checkedDownloadRequest(
          for: target, in: space, credential: credential)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled preflight returned a GET")
      } catch { XCTAssertTrue(error is CancellationError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, cancelledAt)
    }
  }

  func testOwnerScopeWithdrawalStopsCheckedDownloadBeforeNextRead() async throws {
    let transport = FavoritesFixtureTransport(fixture.metadata())
    let client = OpenCloudClient(account: fixture.account, transport: transport)
    do {
      _ = try await client.checkedDownloadRequest(
        for: fixture.item(), in: fixture.space, credential: fixture.credential
      ) {
        if await transport.recorded().count == 1 { throw CancellationError() }
      }
      XCTFail("An inactive owner reached DAV preflight.")
    } catch is CancellationError {}

    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
  }

  func testPreflightHTTPFailureReturnsNoRequestAndDoesNotRetry() async throws {
    for status in [302, 401, 403, 500] {
      let transport = FavoritesFixtureTransport([
        HTTPResponse(status: status, body: Data("private response".utf8))
      ])
      do {
        _ = try await OpenCloudClient(account: fixture.account, transport: transport)
          .checkedDownloadRequest(
            for: fixture.item(), in: fixture.space, credential: fixture.credential)
        XCTFail("A failed discovery returned a file request")
      } catch { XCTAssertEqual(error as? CloudError, .http(status)) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  private func replacing(_ item: CloudItem, size: Int64?) -> CloudItem {
    CloudItem(
      id: item.id, name: item.name, url: item.url, isFolder: item.isFolder, size: size,
      modifiedAt: item.modifiedAt, etag: item.etag)
  }
}
