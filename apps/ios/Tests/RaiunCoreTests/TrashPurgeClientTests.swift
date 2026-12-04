import Foundation
import XCTest

@testable import RaiunCore

private actor TrashPurgeThrowingTransport: HTTPTransport {
  private var calls = 0
  let cancelled: Bool

  init(cancelled: Bool) { self.cancelled = cancelled }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    calls += 1
    if cancelled { throw URLError(.cancelled) }
    throw CloudError.network
  }

  func count() -> Int { calls }
}

final class TrashPurgeClientTests: XCTestCase {
  func testFreshScopedInventoryThenExactSingleItemDeleteAndEmpty204Acknowledgement() async throws {
    let captured = try Self.capture()
    let transport = SearchFixtureTransport(Self.replies())
    let acknowledgement = try await Self.client(transport).permanentlyDelete(
      captured.entries[0], from: captured, credential: TrashFixtures.credential)
    XCTAssertEqual(acknowledgement.accountID, TrashFixtures.account.id)
    XCTAssertEqual(acknowledgement.spaceID, TrashFixtures.space.id)
    XCTAssertEqual(acknowledgement.entryID, "trash-id")
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "DELETE"])
    let request = try XCTUnwrap(requests.last)
    XCTAssertEqual(
      request.url?.absoluteString,
      "https://cloud.example.test/install/dav/spaces/trash-bin/storage-id/trash-id")
    XCTAssertNil(request.httpBody)
    XCTAssertFalse(request.httpShouldHandleCookies)
    XCTAssertEqual(
      request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-trash-token")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    for header in ["Destination", "Overwrite", "Depth", "Purge", "If-Match"] {
      XCTAssertNil(request.value(forHTTPHeaderField: header))
    }
    let bounds = await transport.recordedBounds()
    XCTAssertEqual(bounds.last, 4_096)
  }

  func testCapturedAccountSpaceMembershipAndForeignServerRefuseBeforeRequests() async throws {
    let valid = try Self.capture()
    let entry = valid.entries[0]
    let foreign = CloudSpace(
      id: valid.space.id, name: "Foreign",
      davRoot: URL(string: "https://foreign.invalid/install/dav/spaces/storage-id")!,
      rootItemID: valid.space.rootItemID)
    let listings = [
      TrashListing(accountID: "other", space: valid.space, entries: [entry]),
      TrashListing(accountID: valid.accountID, space: valid.space, entries: []),
      TrashListing(accountID: valid.accountID, space: valid.space, entries: [entry, entry]),
      TrashListing(accountID: valid.accountID, space: foreign, entries: [entry]),
    ]
    for listing in listings {
      let transport = SearchFixtureTransport([])
      do {
        _ = try await Self.client(transport).permanentlyDelete(
          entry, from: listing, credential: TrashFixtures.credential)
        XCTFail("Invalid captured scope reached transport")
      } catch { XCTAssertTrue(error is TrashPurgeError || error is CloudError) }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
    for changed in [Self.entry(entry, accountID: "other"), Self.entry(entry, spaceID: "other")] {
      let captured = TrashListing(
        accountID: valid.accountID, space: valid.space, entries: [changed])
      let transport = SearchFixtureTransport([])
      do {
        _ = try await Self.client(transport).permanentlyDelete(
          changed, from: captured, credential: TrashFixtures.credential)
        XCTFail("Entry from another account or Space reached transport")
      } catch { XCTAssertEqual(error as? TrashPurgeError, .staleTarget) }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testEmptyWildcardNestedAndEncodedTraversalKeysCannotAddressBinOrDescendants() async throws {
    let valid = try Self.capture()
    for id in ["", "*", "**", "a?b", "[ab]", ".", "..", "a/b", "a\\b", "%2F", "%252e%252e"] {
      let entry = Self.entry(valid.entries[0], id: id)
      let captured = TrashListing(accountID: valid.accountID, space: valid.space, entries: [entry])
      let transport = SearchFixtureTransport([])
      do {
        _ = try await Self.client(transport).permanentlyDelete(
          entry, from: captured, credential: TrashFixtures.credential)
        XCTFail("Unsafe key reached inventory or DELETE")
      } catch { XCTAssertTrue(error is CloudError) }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testFreshMissingOrChangedIdentityTypeAndMetadataNeverDispatchDelete() async throws {
    let captured = try Self.capture()
    let cases: [[String]] = [
      [], [TrashFixtures.row(TrashFixtures.bin + "/other")],
      [TrashFixtures.row(folder: true)], [TrashFixtures.row(name: "changed.pdf")],
      [TrashFixtures.row(path: "/Other/report.pdf")],
      [TrashFixtures.row(metadata: "<d:getcontentlength>2</d:getcontentlength>")],
      [TrashFixtures.row(metadata: "<v:integrity-id xmlns:v=\"ocrclone\">marker</v:integrity-id>")],
      [
        TrashFixtures.row(
          metadata:
            "<oc:trashbin-delete-datetime>2026-12-04T01:02:03Z</oc:trashbin-delete-datetime>")
      ],
    ]
    for rows in cases {
      let transport = SearchFixtureTransport([
        SearchFixtures.spaces([TrashFixtures.space]), TrashFixtures.response(rows),
      ])
      do {
        _ = try await Self.client(transport).permanentlyDelete(
          captured.entries[0], from: captured, credential: TrashFixtures.credential)
        XCTFail("Changed target reached DELETE")
      } catch { XCTAssertEqual(error as? TrashPurgeError, .staleTarget) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
    }
  }

  func testDuplicateForeignAndOverLimitInventoryCannotAuthorizePurge() async throws {
    let captured = try Self.capture()
    let rows = [
      [TrashFixtures.row(), TrashFixtures.row()],
      [TrashFixtures.row("https://foreign.invalid" + TrashFixtures.bin + "/trash-id")],
      Array(repeating: TrashFixtures.row(), count: TrashMultistatus.maximumEntries + 2),
    ]
    for collection in rows {
      let transport = SearchFixtureTransport([
        SearchFixtures.spaces([TrashFixtures.space]), TrashFixtures.response(collection),
      ])
      do {
        _ = try await Self.client(transport).permanentlyDelete(
          captured.entries[0], from: captured, credential: TrashFixtures.credential)
        XCTFail("Ambiguous or invalid inventory reached DELETE")
      } catch { XCTAssertTrue(error is CloudError || error is TrashInventoryError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 2)
    }
  }

  func testFreshSpaceRootReplacementStopsBeforeInventoryAndDelete() async throws {
    let captured = try Self.capture()
    let replacement = CloudSpace(
      id: captured.space.id, name: captured.space.name, davRoot: captured.space.davRoot,
      rootItemID: "replacement-root")
    let transport = SearchFixtureTransport([SearchFixtures.spaces([replacement])])
    do {
      _ = try await Self.client(transport).permanentlyDelete(
        captured.entries[0], from: captured, credential: TrashFixtures.credential)
      XCTFail("A replaced Space root reached purge")
    } catch { XCTAssertEqual(error as? TrashInventoryError, .unavailableSpace) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
  }

  func testUnknownAndKnownEncryptedFileAndFolderPurgeIsExactAndNeverDecryptsContent() async throws {
    for folder in [false, true] {
      for encrypted in [false, true] {
        let row = TrashFixtures.row(
          folder: folder, name: encrypted ? "Archive.vault" : "report.pdf")
        let captured = try Self.capture(row: row)
        XCTAssertEqual(captured.entries[0].encryption, encrypted ? .encrypted : .unknown)
        let transport = SearchFixtureTransport(Self.replies(row: row))
        _ = try await Self.client(transport).permanentlyDelete(
          captured.entries[0], from: captured, credential: TrashFixtures.credential)
        let requests = await transport.recorded()
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "DELETE"])
        XCTAssertEqual(requests.last?.url?.path, TrashFixtures.bin + "/trash-id")
      }
    }
  }

  func testCancellationBeforeDispatchIsLocalButAfterDispatchRequiresExplicitFreshRead() async throws
  {
    let captured = try Self.capture()
    let entry = try XCTUnwrap(captured.entries.first)
    let credential = TrashFixtures.credential
    for cancelAt in 0...3 {
      let transport = SearchFixtureTransport(Self.replies(), cancelAtRequest: cancelAt)
      let client = Self.client(transport)
      let task = Task { @Sendable in
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await client.permanentlyDelete(entry, from: captured, credential: credential)
      }
      do {
        _ = try await task.value
        XCTFail("Cancellation returned a purge acknowledgement")
      } catch {
        if cancelAt == 3 {
          XCTAssertEqual(error as? TrashPurgeError, .outcomeUncertain)
        } else {
          XCTAssertTrue(error is CancellationError)
        }
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
  }

  func testEveryUnexpectedPostDispatchResponseIsUncertainWithoutRetryOrImplicitRefresh()
    async throws
  {
    let captured = try Self.capture()
    let responses =
      [200, 207, 302, 403, 409, 500].map { HTTPResponse(status: $0, body: Data()) }
      + [
        HTTPResponse(status: 204, body: Data("unexpected".utf8)),
        HTTPResponse(status: 204, body: Data(), contentRange: "bytes 0-0/1"),
        HTTPResponse(status: 204, body: Data(repeating: 32, count: 4_097)),
      ]
    for response in responses {
      let transport = SearchFixtureTransport(Self.replies(action: response))
      do {
        _ = try await Self.client(transport).permanentlyDelete(
          captured.entries[0], from: captured, credential: TrashFixtures.credential)
        XCTFail("Unexpected response became a purge acknowledgement")
      } catch { XCTAssertEqual(error as? TrashPurgeError, .outcomeUncertain) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "DELETE"])
    }
  }

  func testPostDispatchNetworkAndURLCancellationFailuresCannotClaimNoMutation() async throws {
    let captured = try Self.capture()
    for cancelled in [false, true] {
      let metadata = SearchFixtureTransport(Array(Self.replies().prefix(2)))
      let action = TrashPurgeThrowingTransport(cancelled: cancelled)
      let client = TrashPurgeClient(
        account: TrashFixtures.account, metadataTransport: metadata, actionTransport: action)
      do {
        _ = try await client.permanentlyDelete(
          captured.entries[0], from: captured, credential: TrashFixtures.credential)
        XCTFail("Transport failure became confirmed or safe-to-retry")
      } catch { XCTAssertEqual(error as? TrashPurgeError, .outcomeUncertain) }
      let calls = await action.count()
      XCTAssertEqual(calls, 1)
      let requests = await metadata.recorded()
      XCTAssertEqual(requests.count, 2)
    }
  }

  func testByteDistinctUnicodeTargetCannotBeReplacedByCanonicalEquivalent() async throws {
    let captured = try Self.capture(row: TrashFixtures.row(TrashFixtures.bin + "/caf%C3%A9"))
    let different = TrashFixtures.row(TrashFixtures.bin + "/cafe%CC%81")
    let transport = SearchFixtureTransport(Self.replies(row: different))
    do {
      _ = try await Self.client(transport).permanentlyDelete(
        captured.entries[0], from: captured, credential: TrashFixtures.credential)
      XCTFail("Byte-distinct trash identity reached DELETE")
    } catch { XCTAssertEqual(error as? TrashPurgeError, .staleTarget) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 2)
  }

  private static func capture(row: String = TrashFixtures.row()) throws -> TrashListing {
    TrashListing(
      accountID: TrashFixtures.account.id, space: TrashFixtures.space,
      entries: try TrashFixtures.parse([row]))
  }

  private static func replies(
    row: String = TrashFixtures.row(),
    action: HTTPResponse = HTTPResponse(status: 204, body: Data())
  ) -> [HTTPResponse] {
    [SearchFixtures.spaces([TrashFixtures.space]), TrashFixtures.response([row]), action]
  }

  private static func client(_ transport: SearchFixtureTransport) -> TrashPurgeClient {
    TrashPurgeClient(
      account: TrashFixtures.account, metadataTransport: transport, actionTransport: transport)
  }

  private static func entry(
    _ original: TrashEntry, id: String? = nil, accountID: String? = nil, spaceID: String? = nil
  ) -> TrashEntry {
    TrashEntry(
      accountID: accountID ?? original.accountID, spaceID: spaceID ?? original.spaceID,
      id: id ?? original.id, name: original.name, originalPath: original.originalPath,
      isFolder: original.isFolder, deletedAt: original.deletedAt, size: original.size,
      encryption: original.encryption)
  }
}
