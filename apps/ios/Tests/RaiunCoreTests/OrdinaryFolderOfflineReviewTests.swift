import Foundation
import XCTest

@testable import RaiunCore

private actor FolderReviewAdmissionGate {
  private var checks = 0
  func requireCurrent() throws {
    checks += 1
    if checks == 3 { throw CancellationError() }
  }
}

final class OrdinaryFolderOfflineReviewTests: XCTestCase {
  private let space = SearchFixtures.space
  private var root: CloudItem {
    CloudItem(
      id: "folder", name: "Folder", url: space.davRoot.appendingPathComponent("Folder"),
      isFolder: true, size: nil, modifiedAt: nil, etag: "\"v1\"")
  }

  func testNestedManifestIsCompleteAndReadsMetadataOnly() async throws {
    let nested = root.url.appendingPathComponent("Nested")
    let transport = SearchFixtureTransport(
      try prefix() + [
        report(root.url, id: root.id, children: [row(nested, id: "nested", folder: true)]),
        report(
          nested, id: "nested", children: [row(nested.appendingPathComponent("a.txt"), id: "a")]),
        report(root.url, id: root.id),
      ])
    let scoped = try CheckingBrowsingFixture(
      server: SearchFixtures.server, purpose: .folder(root.url), base: transport)
    let review = try await OpenCloudClient(account: SearchFixtures.account, transport: scoped)
      .reviewOrdinaryFolderOffline(root, in: space, credential: SearchFixtures.credential) {}
    XCTAssertEqual(review.files.map(\.id), ["a"])
    XCTAssertEqual(review.totalBytes, 4)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"] + Array(repeating: "PROPFIND", count: 6))
    XCTAssertTrue(requests.allSatisfy { !$0.allowsCellularAccess })
  }

  func testStaleRootAndEncryptedDescendantFailBeforeAnyContentRead() async throws {
    for responses in [
      try prefix(version: "\"v2\""),
      try prefix() + [
        report(
          root.url, id: root.id,
          children: [
            row(
              root.url.appendingPathComponent("secret"), id: "secret", folder: true,
              integrity: "encrypted")
          ])
      ],
    ] {
      let transport = SearchFixtureTransport(responses)
      await assertRefused(transport)
    }
  }

  func testTwentyOneFilesMissingSelfAndDuplicateIDsAreRefused() async throws {
    let files = (0..<21).map { row(root.url.appendingPathComponent("\($0).txt"), id: "\($0)") }
    for final in [
      report(root.url, id: root.id, children: files),
      SearchFixtures.report([files[0]]),
      report(
        root.url, id: root.id,
        children: [
          row(root.url.appendingPathComponent("a.txt"), id: "same"),
          row(root.url.appendingPathComponent("b.txt"), id: "same"),
        ]),
    ] {
      await assertRefused(SearchFixtureTransport(try prefix() + [final]))
    }
  }

  func testDuplicateAcrossDirectoriesAndLengthOverflowAreRefused() async throws {
    let nested = root.url.appendingPathComponent("Nested")
    await assertRefused(
      SearchFixtureTransport(
        try prefix() + [
          report(
            root.url, id: root.id,
            children: [
              row(nested, id: "nested", folder: true),
              row(root.url.appendingPathComponent("a.txt"), id: "same"),
            ]),
          report(
            nested, id: "nested",
            children: [row(nested.appendingPathComponent("b.txt"), id: "same")]),
        ]))
    await assertRefused(
      SearchFixtureTransport(
        try prefix() + [
          report(
            root.url, id: root.id,
            children: [
              row(root.url.appendingPathComponent("a.txt"), id: "a", length: Int64.max),
              row(root.url.appendingPathComponent("b.txt"), id: "b"),
            ])
        ]))
  }

  func testChangedRootAfterTraversalRefusesManifest() async throws {
    await assertRefused(
      SearchFixtureTransport(
        try prefix() + [
          report(root.url, id: root.id), report(root.url, id: root.id, version: "\"v2\""),
        ]))
  }

  func testReplacedDirectoryAndMissingOrdinaryMarkerAreRefused() async throws {
    let missingMarker = row(root.url.appendingPathComponent("a.txt"), id: "a")
      .replacingOccurrences(of: "<v:integrity-id></v:integrity-id>", with: "")
    for response in [
      report(root.url, id: "replacement"),
      report(root.url, id: root.id, children: [missingMarker]),
    ] {
      await assertRefused(SearchFixtureTransport(try prefix() + [response]))
    }
  }

  func testOwnerAuthorityIsRequiredBeforeFirstRequest() async throws {
    let transport = SearchFixtureTransport([])
    do {
      _ = try await OpenCloudClient(account: SearchFixtures.account, transport: transport)
        .reviewOrdinaryFolderOffline(root, in: space, credential: SearchFixtures.credential) {
          throw CancellationError()
        }
      XCTFail("Lost admission was accepted")
    } catch { XCTAssertTrue(error is CancellationError) }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testOwnerAuthorityLossAfterResponseStopsBeforeDAV() async throws {
    let transport = SearchFixtureTransport(try prefix())
    let gate = FolderReviewAdmissionGate()
    do {
      _ = try await OpenCloudClient(account: SearchFixtures.account, transport: transport)
        .reviewOrdinaryFolderOffline(root, in: space, credential: SearchFixtures.credential) {
          try await gate.requireCurrent()
        }
      XCTFail("Lost admission was accepted")
    } catch { XCTAssertTrue(error is CancellationError) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
  }

  func testPinnedFolderRefreshHydratesTheExactFolderAndBuildsABoundedManifest() async throws {
    let discovery = try pinnedDiscovery()
    let transport = SearchFixtureTransport(
      [
        discovery, discovery,
        report(
          space.davRoot, id: space.rootItemID,
          children: [
            row(root.url, id: root.id, folder: true)
          ]),
      ] + (try prefix()) + [
        report(
          root.url, id: root.id, children: [row(root.url.appendingPathComponent("a.txt"), id: "a")]),
        report(root.url, id: root.id),
      ])
    let scoped = try CheckingBrowsingFixture(
      server: pinAccount.server, purpose: .folder(root.url), base: transport)
    let result = try await OpenCloudClient(account: pinAccount, transport: scoped)
      .reviewPinnedFolderOffline(pinnedFolder(), credential: SearchFixtures.credential) {}
    XCTAssertEqual(result.accountID, pinAccount.id)
    XCTAssertEqual(result.root.id, root.id)
    XCTAssertEqual(result.files.map(\.id), ["a"])
    XCTAssertEqual(result.totalBytes, 4)
    let requests = await transport.recorded()
    XCTAssertEqual(
      requests.map(\.httpMethod),
      ["GET", "GET", "PROPFIND", "GET"] + Array(repeating: "PROPFIND", count: 5))
    XCTAssertTrue(requests.allSatisfy { !$0.allowsCellularAccess })
  }

  func testPinnedFolderRejectsAReplacementAtItsOldLocation() async throws {
    let discovery = try pinnedDiscovery()
    let transport = SearchFixtureTransport([
      discovery, discovery,
      report(
        space.davRoot, id: space.rootItemID,
        children: [row(root.url, id: "replacement", folder: true)]),
    ])
    do {
      _ = try await OpenCloudClient(account: pinAccount, transport: transport)
        .reviewPinnedFolderOffline(pinnedFolder(), credential: SearchFixtures.credential) {}
      XCTFail("A replacement folder received a refresh manifest.")
    } catch { XCTAssertEqual(error as? SearchHydrationError, .staleResource) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND"])
  }

  private var pinAccount: CloudAccount {
    CloudAccount(
      id: "11111111-1111-4111-8111-111111111111", server: SearchFixtures.server,
      displayName: "Synthetic")
  }

  private func pinnedFolder() -> OfflineFolderPin {
    OfflineFolderPin(
      accountID: pinAccount.id, spaceID: space.id, folderID: root.id, folderURL: root.url,
      displayName: root.name)
  }

  private func pinnedDiscovery() throws -> HTTPResponse {
    let response = try XCTUnwrap(prefix().first)
    let endpoint = try EndpointPolicy(server: pinAccount.server).graphEndpoint()
    return HTTPResponse(status: response.status, body: response.body, url: endpoint)
  }

  private func review(_ transport: SearchFixtureTransport) async throws
    -> OrdinaryFolderOfflineReview
  {
    try await OpenCloudClient(account: SearchFixtures.account, transport: transport)
      .reviewOrdinaryFolderOffline(
        root, in: space, credential: SearchFixtures.credential,
        requireCurrent: {})
  }

  private func assertRefused(_ transport: SearchFixtureTransport) async {
    do {
      _ = try await review(transport)
      XCTFail("Unsafe manifest was accepted")
    } catch {}
    let requests = await transport.recorded()
    XCTAssertTrue(
      requests.allSatisfy { $0.httpMethod == "PROPFIND" || $0.url?.path.contains("graph") == true })
  }

  private func prefix(version: String = "\"v1\"") throws -> [HTTPResponse] {
    var drive = EncryptedSpaceFixtures.drive(
      id: space.id, rootID: space.rootItemID,
      url: space.davRoot, encrypted: false)
    drive["driveType"] = "personal"
    return [
      try EncryptedSpaceFixtures.page([drive]), report(space.davRoot, id: space.rootItemID),
      report(root.url, id: root.id), report(root.url, id: root.id, version: version),
    ]
  }

  private func report(_ url: URL, id: String, version: String = "\"v1\"", children: [String] = [])
    -> HTTPResponse
  {
    SearchFixtures.report([row(url, id: id, folder: true, version: version)] + children)
  }

  private func row(
    _ url: URL, id: String, folder: Bool = false, version: String = "\"v1\"",
    length: Int64 = 4, integrity: String = ""
  ) -> String {
    SearchFixtures.row(
      url.absoluteString, id: id, folder: folder,
      extra: "<d:getetag>\(version)</d:getetag><d:getcontentlength>\(length)</d:getcontentlength>",
      integrity: integrity)
  }
}
