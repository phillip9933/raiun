import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class InternalShareOutcomeTests: XCTestCase {
  private let fixture = ItemSharingFixtures.self
  private let grants = InternalShareFixtures.self

  func testChangedOrMalformedCreateResponsesAreUncertainAndNeverRetried() async throws {
    var invalid: [InternalShareRecordingTransport.Reply] = [
      .failure, .cancelled, .response(.init(status: 302, body: Data())),
      .response(.init(status: 500, body: Data())),
      .response(.init(status: 200, body: Data("private-server-detail".utf8))),
      .response(.init(status: 200, body: Data(repeating: 32, count: 64 * 1_024 + 1))),
      .response(fixture.ocs([])),
      .response(fixture.ocs(grants.share(), extraMeta: ["next": "/more"])),
      .response(fixture.ocs(grants.share(), extraMeta: ["totalitems": 2])),
    ]
    for (key, value) in [
      ("share_with", "other"), ("item_source", "other"), ("share_type", 1),
      ("permissions", 3), ("item_type", "folder"),
    ] as [(String, Any)] {
      var row = grants.share()
      row[key] = value
      invalid.append(.response(fixture.ocs(row)))
    }
    for key in ["share_with", "item_source", "item_type", "permissions"] {
      var row = grants.share()
      row.removeValue(forKey: key)
      invalid.append(.response(fixture.ocs(row)))
    }
    for reply in invalid {
      let metadata = InternalShareRecordingTransport(grants.inspection(fixture.item()))
      let actions = InternalShareRecordingTransport([reply])
      do {
        _ = try await create(metadata, actions)
        XCTFail("Unverified grant was acknowledged")
      } catch {
        XCTAssertEqual(error as? InternalShareError, .outcomeUncertain)
        XCTAssertFalse(error.localizedDescription.contains("private"))
      }
      let writes = await actions.recorded()
      XCTAssertEqual(writes.count, 1)
    }
  }

  func testRevokeNeedsEmptyOCSSuccessNotHTTP204OrUnexpectedRows() async throws {
    let row = grants.share()
    let captured = try grants.captured(row)
    for response in [
      HTTPResponse(status: 204, body: Data()), fixture.ocs([row]),
      fixture.ocs([:]), fixture.ocs([], extraMeta: ["totalitems": 1]),
      HTTPResponse(status: 200, body: fixture.ocs([]).body, contentRange: "bytes 0-1/10"),
    ] {
      let metadata = InternalShareRecordingTransport(grants.inspection(fixture.item(), rows: [row]))
      let actions = InternalShareRecordingTransport([.response(response)])
      do {
        _ = try await client(metadata, actions).revoke(
          captured, for: fixture.item(), in: fixture.space,
          credential: fixture.credential)
        XCTFail("Unconfirmed revoke was acknowledged")
      } catch { XCTAssertEqual(error as? InternalShareError, .outcomeUncertain) }
      let writes = await actions.recorded()
      XCTAssertEqual(writes.count, 1)
    }
  }

  func testKnownHTTPAndOCSRejectionsStayRedacted() async {
    for response in [
      HTTPResponse(status: 403, body: Data("private-denial".utf8)),
      fixture.ocs([], status: 403, message: "private-denial"),
    ] {
      let metadata = InternalShareRecordingTransport(grants.inspection(fixture.item()))
      let actions = InternalShareRecordingTransport([.response(response)])
      do {
        _ = try await create(metadata, actions)
        XCTFail("Denied grant was acknowledged")
      } catch {
        XCTAssertEqual(error as? InternalShareError, .serverRejected(403))
        XCTAssertFalse(error.localizedDescription.contains("private-denial"))
      }
      let writes = await actions.recorded()
      XCTAssertEqual(writes.count, 1)
    }
  }

  func testFreshUnsupportedReplacedAndEncryptedTargetsNeverReachActionTransport() async {
    let cases = [
      [InternalShareRecordingTransport.Reply.response(fixture.capability(["api_enabled": false]))],
      [
        .response(fixture.capability()), .response(fixture.discovery()),
        .response(
          fixture.listing([fixture.rootRow(), fixture.row(fixture.item().url, id: "other")])),
      ],
      [
        .response(fixture.capability()), .response(fixture.discovery()),
        .response(
          fixture.listing([
            fixture.rootRow(),
            fixture.row(
              fixture.item().url,
              id: fixture.item().id, encrypted: true),
          ])),
      ],
    ]
    for replies in cases {
      let metadata = InternalShareRecordingTransport(replies)
      let actions = InternalShareRecordingTransport([])
      do {
        _ = try await create(metadata, actions)
        XCTFail("Unadmitted target sent a grant")
      } catch {
        XCTAssertTrue(
          error is CloudError || error is SearchHydrationError || error is ItemSharingError)
      }
      let writes = await actions.recorded()
      XCTAssertTrue(writes.isEmpty)
    }
  }

  func testCancellationBeforeSendStopsAndAfterSendRemainsUncertain() async {
    for stage in [0, 4, 5] {
      let metadata = InternalShareRecordingTransport(
        grants.inspection(fixture.item()),
        cancelAt: stage == 4 ? 4 : nil)
      let actions = InternalShareRecordingTransport(
        [.response(fixture.ocs(grants.share()))],
        cancelAt: stage == 5 ? 1 : nil)
      let task = Task {
        if stage == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await self.create(metadata, actions)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled grant was acknowledged")
      } catch {
        if stage == 5 {
          XCTAssertEqual(error as? InternalShareError, .outcomeUncertain)
        } else {
          XCTAssertTrue(error is CancellationError)
        }
      }
      let writes = await actions.recorded()
      XCTAssertEqual(writes.count, stage == 5 ? 1 : 0)
    }
  }

  private func create(_ metadata: any HTTPTransport, _ actions: any HTTPTransport) async throws
    -> InternalShareAcknowledgement
  {
    let item = fixture.item()
    let context = grants.context(item)
    return try await client(metadata, actions).create(
      grants.recipient(context), permissions: 1,
      context: context, for: item, in: fixture.space, credential: fixture.credential)
  }

  private func client(_ metadata: any HTTPTransport, _ actions: any HTTPTransport)
    -> InternalSharesClient
  {
    InternalSharesClient(
      account: fixture.account, metadataTransport: metadata, actionTransport: actions)
  }
}
