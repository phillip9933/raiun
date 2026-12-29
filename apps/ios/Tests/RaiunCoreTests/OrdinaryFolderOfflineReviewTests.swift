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

  func testTwentyTwentyOneAndTwoHundredFiftyFilesUseBoundedBatchesAcrossSubfolders()
    async throws
  {
    for (count, expectedBatches) in [
      (20, [20]), (21, [20, 1]), (250, Array(repeating: 20, count: 12) + [10]),
    ] {
      let review = try await review(treeFixture(count: count))
      let plan = try review.downloadPlan(using: [])
      XCTAssertEqual(plan.batches.map(\.count), expectedBatches)
      XCTAssertEqual(plan.batches.flatMap { $0 }.map(\.id), (0..<count).map(String.init))
      XCTAssertEqual(plan.remainingCount, count)
      XCTAssertEqual(plan.remainingBytes, Int64(count * 4))
      XCTAssertEqual(plan.savedCount, 0)
      let last = try XCTUnwrap(review.files.last)
      XCTAssertEqual(
        review.ancestorIDs(for: last), [Data(root.id.utf8), Data("nested".utf8)])
    }
  }

  func testInterruptedReviewResumesFromCommittedCopiesAndPreservesFailedRefresh() async throws {
    let location = FileManager.default.temporaryDirectory.appendingPathComponent(
      "raiun-offline-folder-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: location) }
    let catalog = OfflineCatalog(root: location)
    let initial = try await review(treeFixture(count: 21), account: pinAccount)
    for item in initial.files.prefix(20) {
      let receipt = OfflineRecord(accountID: pinAccount.id, item: item, spaceID: space.id)
      let stage = try catalog.stagingURL(for: receipt)
      try Data("data".utf8).write(to: stage)
      _ = try catalog.commit(receipt, downloadedFile: stage)
    }

    let reopened = OfflineCatalog(root: location)
    let resumed = try await review(treeFixture(count: 21), account: pinAccount)
    let saved = try reopened.read(accountID: pinAccount.id)
    let remaining = try resumed.downloadPlan(using: saved)
    XCTAssertEqual(remaining.savedCount, 20)
    XCTAssertEqual(remaining.batches.flatMap { $0 }.map(\.id), ["20"])
    XCTAssertEqual(remaining.remainingBytes, 4)
    XCTAssertTrue(try reopened.read(accountID: UUID().uuidString).isEmpty)

    let changed = try await review(
      treeFixture(count: 21, firstVersion: "\"v2\""), account: pinAccount)
    let refresh = try changed.downloadPlan(using: saved)
    XCTAssertEqual(refresh.savedCount, 19)
    XCTAssertEqual(refresh.batches.flatMap { $0 }.map(\.id), ["0", "20"])
    let previous = try XCTUnwrap(refresh.previousCopies[Data("0".utf8)])
    let replacement = OfflineRecord(
      accountID: pinAccount.id, item: changed.files[0], spaceID: space.id)
    let damagedStage = try reopened.stagingURL(for: replacement)
    try Data("short?".utf8).write(to: damagedStage)
    XCTAssertThrowsError(
      try reopened.commit(replacement, downloadedFile: damagedStage, replacing: previous))
    XCTAssertEqual(try reopened.read(accountID: pinAccount.id), saved)
    XCTAssertEqual(
      try Data(contentsOf: reopened.fileURL(for: previous)), Data("data".utf8))
  }

  func testMovedFilePreservesItsOfflineCopyWhileOtherFilesRemainEligible() async throws {
    let location = FileManager.default.temporaryDirectory.appendingPathComponent(
      "raiun-offline-folder-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: location) }
    let catalog = OfflineCatalog(root: location)
    let initial = try await review(treeFixture(count: 2), account: pinAccount)
    let record = OfflineRecord(
      accountID: pinAccount.id, item: initial.files[0], spaceID: space.id)
    let staging = try catalog.stagingURL(for: record)
    try Data("data".utf8).write(to: staging)
    let oldFile = try catalog.commit(record, downloadedFile: staging)

    let changed = try await review(
      treeFixture(count: 2, firstName: "Renamed.txt"), account: pinAccount)
    let inventory = try catalog.read(accountID: pinAccount.id)
    let plan = try changed.downloadPlan(using: inventory)
    XCTAssertEqual(plan.movedFiles.map(\.name), ["Renamed.txt"])
    XCTAssertEqual(plan.savedCount, 0)
    XCTAssertEqual(plan.remainingCount, 1)
    XCTAssertEqual(plan.remainingBytes, 4)
    XCTAssertEqual(plan.batches.flatMap { $0 }.map(\.id), ["1"])
    XCTAssertEqual(plan.previousCopies[Data("0".utf8)], record)
    XCTAssertEqual(try Data(contentsOf: oldFile), Data("data".utf8))
    let duplicated = OfflineRecord(
      accountID: pinAccount.id, item: record.item, spaceID: space.id)
    XCTAssertThrowsError(try changed.downloadPlan(using: inventory + [duplicated])) {
      XCTAssertEqual($0 as? OfflineCatalogError, .invalidRecord)
    }
  }

  func testDownloadRequestRefusesReplacementOfAReviewedAncestor() async throws {
    let nested = root.url.appendingPathComponent("Nested")
    let file = nested.appendingPathComponent("file.txt")
    let reviewed = CloudItem(
      id: "file", name: "file.txt", url: file, isFolder: false, size: 4,
      modifiedAt: nil, etag: "\"v1\"")
    for nestedID in ["nested", "replacement"] {
      let transport = SearchFixtureTransport([
        SearchFixtures.spaces(),
        report(
          space.davRoot, id: space.rootItemID, children: [row(root.url, id: root.id, folder: true)]),
        report(root.url, id: root.id, children: [row(nested, id: nestedID, folder: true)]),
        report(nested, id: nestedID, children: [row(file, id: reviewed.id)]),
      ])
      let client = OpenCloudClient(account: SearchFixtures.account, transport: transport)
      do {
        let request = try await client.checkedDownloadRequest(
          for: reviewed, in: space, credential: SearchFixtures.credential,
          expectedAncestorIDs: [Data(root.id.utf8), Data("nested".utf8)])
        XCTAssertEqual(nestedID, "nested")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"v1\"")
      } catch {
        XCTAssertEqual(nestedID, "replacement")
        XCTAssertEqual(error as? CloudError, .preconditionRequired)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "PROPFIND", "PROPFIND"])
    }
  }

  func testMissingSelfAndDuplicateIDsAreRefused() async throws {
    for final in [
      SearchFixtures.report([row(root.url.appendingPathComponent("a.txt"), id: "a")]),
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

  func testPartialOrDeniedInventoryCannotProduceADownloadPlan() async throws {
    let href = root.url.appendingPathComponent("denied.txt").absoluteString
    let denied =
      "<d:response><d:href>\(href)</d:href><d:status>HTTP/1.1 403 Forbidden</d:status></d:response>"
    let incomplete = report(root.url, id: root.id)
    for response in [
      report(root.url, id: root.id, children: [denied]),
      HTTPResponse(status: incomplete.status, body: incomplete.body, link: "<next>; rel=\"next\""),
    ] {
      let transport = SearchFixtureTransport(try prefix() + [response])
      await assertRefused(transport)
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 5)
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

  private func review(
    _ transport: SearchFixtureTransport, account: CloudAccount = SearchFixtures.account
  ) async throws
    -> OrdinaryFolderOfflineReview
  {
    try await OpenCloudClient(account: account, transport: transport)
      .reviewOrdinaryFolderOffline(
        root, in: space, credential: SearchFixtures.credential,
        requireCurrent: {})
  }

  private func treeFixture(
    count: Int, firstVersion: String = "\"v1\"", firstName: String = "0.txt"
  ) throws
    -> SearchFixtureTransport
  {
    let nested = root.url.appendingPathComponent("Nested")
    return SearchFixtureTransport(
      try prefix() + [
        report(
          root.url, id: root.id,
          children: [
            row(root.url.appendingPathComponent(firstName), id: "0", version: firstVersion),
            row(nested, id: "nested", folder: true),
          ]),
        report(
          nested, id: "nested",
          children: (1..<count).map {
            row(nested.appendingPathComponent("\($0).txt"), id: String($0))
          }),
        report(root.url, id: root.id),
      ])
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
