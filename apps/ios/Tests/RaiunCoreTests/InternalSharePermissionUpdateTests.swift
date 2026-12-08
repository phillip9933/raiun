import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class InternalSharePermissionUpdateTests: XCTestCase {
  private let fixture = ItemSharingFixtures.self
  private let grants = InternalShareFixtures.self

  func testUpdatesFreshUserFileAndGroupFolderWithOnlyCanonicalPermissions() async throws {
    for kind in [0, 1] {
      let item = fixture.item(folder: kind == 1)
      let permissions = kind == 1 ? 31 : 19
      let id = "grant/id+%2F"
      let row = grants.share(id: id, item: item, kind: kind)
      let captured = try grants.captured(row, item: item)
      XCTAssertTrue(InternalSharesClient.canUpdatePermissions(captured, for: item))
      let metadata = InternalShareRecordingTransport(grants.inspection(item, rows: [row]))
      var updated = grants.share(id: id, item: item, kind: kind, permissions: permissions)
      updated["file_source"] = item.id
      let actions = InternalShareRecordingTransport([
        .response(fixture.ocs(updated, status: 200, extraMeta: ["status": "ok"]))
      ])

      let result = try await client(metadata, actions).updatePermissions(
        captured, permissions: permissions, for: item, in: fixture.space,
        credential: fixture.credential
      ) {
        let reads = await metadata.recorded()
        let writes = await actions.recorded()
        await MainActor.run {
          XCTAssertEqual(reads.map(\.httpMethod), ["GET", "GET", "PROPFIND", "GET"])
          XCTAssertTrue(writes.isEmpty)
        }
      }

      XCTAssertEqual(result.shareID, id)
      let writes = await actions.recorded()
      let limits = await actions.limits()
      XCTAssertEqual(writes.count, 1)
      XCTAssertEqual(writes.first?.httpMethod, "PUT")
      XCTAssertEqual(writes.first?.httpBody, Data("permissions=\(permissions)".utf8))
      XCTAssertEqual(
        writes.first?.url?.absoluteString,
        "https://cloud.example.test/ocs/v2.php/apps/files_sharing/api/v1/shares/grant%2Fid%2B%252F?format=json"
      )
      XCTAssertEqual(limits, [64 * 1_024])
    }
  }

  func testInvalidNoOpInheritedPublicGuestAndSpaceSelectionsNeverReadOrWrite() async throws {
    let item = fixture.item()
    let empty = InternalShareRecordingTransport([])
    let client = client(empty, empty)
    let captured = try grants.captured(grants.share())
    for bits in [Int.min, 0, 1, 5, 9, 32, Int.max] {
      do {
        _ = try await client.updatePermissions(
          captured, permissions: bits, for: item, in: fixture.space, credential: fixture.credential)
        XCTFail("An invalid or unchanged file mask was admitted")
      } catch { XCTAssertEqual(error as? InternalShareError, .invalidPermissions) }
    }
    let root = fixture.item(url: fixture.space.davRoot, id: fixture.space.rootItemID, folder: true)
    var cases = [
      (try grants.captured(grants.share(kind: 3)), item),
      (try grants.captured(grants.share(kind: 7)), item),
      (try grants.captured(grants.share(item: fixture.item(id: "ancestor"))), item),
      (try grants.captured(grants.share(id: "share/../id")), item),
      (try grants.captured(grants.share(item: root), item: root), root),
    ]
    for subtype in [1, 99, true, "guest", NSNull()] as [Any] {
      var row = grants.share()
      row["share_with_user_type"] = subtype
      cases.append((try grants.captured(row), item))
    }
    var ambiguous = grants.share()
    ambiguous.removeValue(forKey: "share_with_user_type")
    cases.append((try grants.captured(ambiguous), item))
    for (captured, item) in cases {
      if item.id != fixture.space.rootItemID {
        XCTAssertFalse(InternalSharesClient.canUpdatePermissions(captured, for: item))
      }
      do {
        _ = try await client.updatePermissions(
          captured, permissions: 3, for: item, in: fixture.space, credential: fixture.credential)
        XCTFail("A grant outside the direct ordinary item scope was admitted")
      } catch { XCTAssertEqual(error as? InternalShareError, .unverifiedShare) }
    }
    let requests = await empty.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testMissingOrChangedFreshGrantCannotDispatchEvenIfAlreadyAtRequestedMask() async throws {
    let item = fixture.item()
    let captured = try grants.captured(grants.share(recipient: "café"))
    var guest = grants.share(recipient: "café")
    guest["share_with_user_type"] = 1
    let changed = [
      [], [grants.share(id: "other", recipient: "café")],
      [grants.share(recipient: "café", permissions: 3)],
      [grants.share(recipient: "cafe\u{301}")],
      [grants.share(recipient: "café", kind: 1)],
      [guest],
    ]
    let actions = InternalShareRecordingTransport([])
    for rows in changed {
      let metadata = InternalShareRecordingTransport(grants.inspection(item, rows: rows))
      do {
        _ = try await client(metadata, actions).updatePermissions(
          captured, permissions: 3, for: item, in: fixture.space, credential: fixture.credential)
        XCTFail("A stale selection was admitted")
      } catch { XCTAssertEqual(error as? InternalShareError, .unverifiedShare) }
    }
    let writes = await actions.recorded()
    XCTAssertTrue(writes.isEmpty)
  }

  func testFinalAdmissionFailureAndCancellationRemainPreSendFailures() async throws {
    let item = fixture.item()
    let row = grants.share()
    let captured = try grants.captured(row)
    let actions = InternalShareRecordingTransport([])
    for cancelled in [false, true] {
      let metadata = InternalShareRecordingTransport(grants.inspection(item, rows: [row]))
      let client = client(metadata, actions)
      let task = Task {
        try await client.updatePermissions(
          captured, permissions: 3, for: item, in: fixture.space, credential: fixture.credential
        ) {
          if cancelled {
            withUnsafeCurrentTask { $0?.cancel() }
          } else {
            throw CloudError.invalidEndpoint
          }
        }
      }
      do {
        _ = try await task.value
        XCTFail("An invalid admission dispatched an action")
      } catch {
        if cancelled {
          XCTAssertTrue(error is CancellationError)
        } else {
          XCTAssertEqual(error as? CloudError, .invalidEndpoint)
        }
      }
      let reads = await metadata.recorded()
      XCTAssertEqual(reads.count, 4)
    }
    let writes = await actions.recorded()
    XCTAssertTrue(writes.isEmpty)
  }

  func testAnyPostSendFailureOrUnverifiedAcknowledgementIsUncertainAndNeverRetried() async throws {
    let item = fixture.item()
    let row = grants.share(recipient: "café")
    let captured = try grants.captured(row)
    let updated = grants.share(recipient: "café", permissions: 3)
    var replies: [InternalShareRecordingTransport.Reply] = [
      .failure, .cancelled,
      .response(HTTPResponse(status: 404, body: Data())),
      .response(fixture.ocs(updated, status: 404)),
      .response(HTTPResponse(status: 403, body: Data())),
      .response(fixture.ocs(updated, status: 403)),
      .response(fixture.ocs([updated])),
      .response(fixture.ocs(updated, extraMeta: ["totalitems": "2"])),
      .response(fixture.ocs(updated, extraMeta: ["next": "https://other.example.test/"])),
      .response(fixture.ocs(updated, extraMeta: ["status": "failure"])),
      .response(HTTPResponse(status: 200, body: Data(repeating: 65, count: 64 * 1_024 + 1))),
    ]
    for (key, value) in [
      ("id", "other"), ("share_with", "cafe\u{301}"), ("share_type", 1), ("share_type", 3),
      ("item_source", "other"), ("file_source", "other"), ("item_type", "folder"),
      ("share_with_user_type", 1), ("share_with_user_type", NSNull()),
      ("permissions", 1), ("permissions", true), ("permissions", NSNull()),
    ] as [(String, Any)] {
      var contradicted = updated
      contradicted[key] = value
      replies.append(.response(fixture.ocs(contradicted)))
    }
    var missingSubtype = updated
    missingSubtype.removeValue(forKey: "share_with_user_type")
    replies.append(.response(fixture.ocs(missingSubtype)))
    for reply in replies {
      let metadata = InternalShareRecordingTransport(grants.inspection(item, rows: [row]))
      let actions = InternalShareRecordingTransport([reply, .response(fixture.ocs(updated))])
      do {
        _ = try await client(metadata, actions).updatePermissions(
          captured, permissions: 3, for: item, in: fixture.space, credential: fixture.credential)
        XCTFail("An unverified mutation was acknowledged")
      } catch { XCTAssertEqual(error as? InternalShareError, .outcomeUncertain) }
      let writes = await actions.recorded()
      XCTAssertEqual(writes.count, 1)
    }
  }

  private func client(_ metadata: any HTTPTransport, _ actions: any HTTPTransport)
    -> InternalSharesClient
  {
    InternalSharesClient(
      account: fixture.account, metadataTransport: metadata, actionTransport: actions)
  }
}
