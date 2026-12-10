import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class InternalSharesClientTests: XCTestCase {
  private let fixture = ItemSharingFixtures.self
  private let internalFixture = InternalShareFixtures.self

  func testUserAndGroupCreateReturnOnlyVerifiedAcknowledgementAndExactInternalForm() async throws {
    for kind in [RecipientKind.user, .group] {
      let item = fixture.item(id: "storage$id!/A+B%2F")
      let context = internalFixture.context(item)
      let recipient = internalFixture.recipient(context, id: "cafe\u{301}+&/%2F", kind: kind)
      let metadata = InternalShareRecordingTransport(internalFixture.inspection(item))
      let actions = InternalShareRecordingTransport([
        .response(
          fixture.ocs(
            internalFixture.share(
              item: item, recipient: recipient.id, kind: kind.rawValue, permissions: 19)))
      ])
      let result = try await client(metadata, actions).create(
        recipient, permissions: 19,
        context: context, for: item, in: fixture.space, credential: fixture.credential)
      XCTAssertEqual(result.shareID, "share/id")
      let reads = await metadata.recorded()
      XCTAssertEqual(reads.map(\.httpMethod), ["GET", "GET", "PROPFIND", "GET"])
      let writes = await actions.recorded()
      XCTAssertEqual(writes.count, 1)
      XCTAssertEqual(
        writes.first?.httpBody,
        InternalShareActionPolicy.form([
          "space": item.id, "shareType": String(kind.rawValue), "shareWith": recipient.id,
          "permissions": "19",
        ]))
      let bounds = await actions.limits()
      XCTAssertEqual(bounds, [64 * 1_024])
      XCTAssertFalse(String(reflecting: result).contains("private-public-token"))
    }
  }

  func testAllSupportedMasksAndNoUnsupportedMasksAreAdmittedBeforeNetwork() async throws {
    for folder in [false, true] {
      let item = fixture.item(folder: folder)
      let context = internalFixture.context(item)
      let recipient = internalFixture.recipient(context)
      for bits in [-1, 0] + Array(1...33) {
        let allowed =
          folder ? bits > 0 && bits < 32 && bits % 2 == 1 : [1, 3, 17, 19].contains(bits)
        let metadata = InternalShareRecordingTransport(internalFixture.inspection(item))
        let actions = InternalShareRecordingTransport([
          .response(
            fixture.ocs(
              internalFixture.share(item: item, permissions: bits)))
        ])
        do {
          _ = try await client(metadata, actions).create(
            recipient, permissions: bits,
            context: context, for: item, in: fixture.space, credential: fixture.credential)
          XCTAssertTrue(allowed)
        } catch {
          XCTAssertFalse(allowed)
          XCTAssertEqual(error as? InternalShareError, .invalidPermissions)
        }
        let writes = await actions.recorded()
        let reads = await metadata.recorded()
        XCTAssertEqual(writes.count, allowed ? 1 : 0)
        XCTAssertEqual(reads.count, allowed ? 4 : 0)
      }
    }
  }

  func testMismatchedSearchTicketQueryAccountServerSpaceAndItemNeverReadOrWrite() async throws {
    let item = fixture.item()
    let context = internalFixture.context(item)
    let foreign = CloudAccount(id: "ACCOUNT", server: fixture.server, displayName: "Foreign")
    let otherServer = CloudAccount(
      id: fixture.account.id,
      server: URL(string: "https://other.example.test")!, displayName: "Other")
    let space = CloudSpace(
      id: "other", name: fixture.space.name,
      davRoot: fixture.space.davRoot, rootItemID: fixture.space.rootItemID)
    let changedRoot = CloudSpace(
      id: fixture.space.id, name: fixture.space.name,
      davRoot: fixture.space.davRoot, rootItemID: "other-root")
    let changedURL = CloudSpace(
      id: fixture.space.id, name: fixture.space.name,
      davRoot: fixture.space.davRoot.appendingPathComponent("other"),
      rootItemID: fixture.space.rootItemID)
    let otherItem = fixture.item(id: "other")
    let contexts = [
      internalFixture.context(item),
      internalFixture.context(item, id: context.id, query: "new query"),
      internalFixture.context(item, account: foreign, id: context.id),
      internalFixture.context(item, account: otherServer, id: context.id),
      internalFixture.context(item, space: space, id: context.id),
      internalFixture.context(item, space: changedRoot, id: context.id),
      internalFixture.context(item, space: changedURL, id: context.id),
      internalFixture.context(
        fixture.item(url: item.url.appendingPathExtension("other")), id: context.id),
      internalFixture.context(fixture.item(url: item.url, folder: true), id: context.id),
      internalFixture.context(otherItem, id: context.id),
    ]
    let empty = InternalShareRecordingTransport([])
    for selected in contexts {
      do {
        _ = try await client(empty, empty).create(
          internalFixture.recipient(selected), permissions: 1,
          context: context, for: item, in: fixture.space, credential: fixture.credential)
        XCTFail("Mismatched recipient context was admitted")
      } catch { XCTAssertEqual(error as? InternalShareError, .invalidRecipient) }
    }
    let requests = await empty.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testCreateChecksExpectedAccountAndTargetEvenWhenBothCapturedContextsAgree() async throws {
    let item = fixture.item()
    let foreign = CloudAccount(id: "ACCOUNT", server: fixture.server, displayName: "Foreign")
    let context = internalFixture.context(item, account: foreign)
    let empty = InternalShareRecordingTransport([])
    do {
      _ = try await client(empty, empty).create(
        internalFixture.recipient(context), permissions: 1,
        context: context, for: item, in: fixture.space, credential: fixture.credential)
      XCTFail("Foreign recipient context reached network")
    } catch { XCTAssertEqual(error as? InternalShareError, .invalidRecipient) }
    let requests = await empty.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testChangedOrMissingFreshGrantCannotRevokeCapturedSelection() async throws {
    let original = internalFixture.share(recipient: "café")
    let captured = try internalFixture.captured(original)
    var changes: [[[String: Any]]] = [[], [internalFixture.share(id: "other")]]
    for (key, value) in [
      ("share_with", "cafe\u{301}"), ("item_source", "other"), ("share_type", 1),
      ("permissions", 3), ("item_type", "folder"),
    ] as [(String, Any)] {
      var row = original
      row[key] = value
      changes.append([row])
    }
    for rows in changes {
      let metadata = InternalShareRecordingTransport(
        internalFixture.inspection(fixture.item(), rows: rows))
      let actions = InternalShareRecordingTransport([])
      do {
        _ = try await client(metadata, actions).revoke(
          captured, for: fixture.item(), in: fixture.space,
          credential: fixture.credential)
        XCTFail("Changed grant was revoked")
      } catch { XCTAssertEqual(error as? InternalShareError, .unverifiedShare) }
      let writes = await actions.recorded()
      XCTAssertTrue(writes.isEmpty)
    }
  }

  func testUnknownInheritedPublicAndUnspecifiedCapturedSharesNeverReachNetwork() async throws {
    var rows: [[String: Any]] = []
    for (key, value) in [
      ("share_type", 3), ("share_type", 99), ("item_source", "ancestor"),
      ("permissions", 64), ("permissions", 4), ("item_type", "unknown"), ("share_with", " "),
    ] as [(String, Any)] {
      var row = internalFixture.share()
      row[key] = value
      rows.append(row)
    }
    var missing = internalFixture.share()
    missing.removeValue(forKey: "item_source")
    rows.append(missing)
    let empty = InternalShareRecordingTransport([])
    for row in rows {
      let captured = try internalFixture.captured(row)
      XCTAssertFalse(InternalSharesClient.canRevoke(captured, for: fixture.item()))
      do {
        _ = try await client(empty, empty).revoke(
          captured, for: fixture.item(), in: fixture.space,
          credential: fixture.credential)
        XCTFail("Unverified grant reached network")
      } catch { XCTAssertEqual(error as? InternalShareError, .unverifiedShare) }
    }
    let requests = await empty.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testRevokeFreshMatchingUserAndGroupGrantsUsesOneEncodedShareID() async throws {
    for kind in [0, 1] {
      let item = fixture.item(folder: kind == 1)
      let row = internalFixture.share(item: item, kind: kind, permissions: kind == 1 ? 31 : 19)
      let captured = try internalFixture.captured(row, item: item)
      XCTAssertTrue(InternalSharesClient.canRevoke(captured, for: item))
      XCTAssertFalse(
        InternalSharesClient.canRevoke(
          captured, for: fixture.item(folder: kind == 1, encrypted: true)))
      let metadata = InternalShareRecordingTransport(internalFixture.inspection(item, rows: [row]))
      var deletedRow = internalFixture.share(
        item: item, kind: kind, permissions: kind == 1 ? 31 : 19)
      deletedRow["id"] = ""
      deletedRow["file_source"] = item.id
      deletedRow.removeValue(forKey: "url")
      deletedRow.removeValue(forKey: "token")
      deletedRow.removeValue(forKey: "password")
      let deleteReply = kind == 0 ? fixture.ocs(deletedRow) : fixture.ocs([])
      let actions = InternalShareRecordingTransport([.response(deleteReply)])
      let result = try await client(metadata, actions).revoke(
        captured, for: item,
        in: fixture.space, credential: fixture.credential)
      XCTAssertEqual(result.shareID, "share/id")
      let requests = await actions.recorded()
      XCTAssertEqual(requests.count, 1)
      XCTAssertEqual(requests.first?.httpMethod, "DELETE")
      XCTAssertNil(requests.first?.httpBody)
      XCTAssertEqual(
        requests.first?.url?.absoluteString,
        "https://cloud.example.test/ocs/v2.php/apps/files_sharing/api/v1/shares/share%2Fid?format=json"
      )
      let reads = await metadata.recorded()
      XCTAssertEqual(reads.count, 4)
    }
  }

  func testRevaOrdinaryRevokeAcknowledgementMustMatchCapturedGrant() async throws {
    let item = fixture.item()
    let capturedRow = internalFixture.share(
      item: item, recipient: "person", kind: 0, permissions: 19)
    let captured = try internalFixture.captured(capturedRow, item: item)

    for (key, value) in [
      ("share_type", 1), ("item_source", "another-resource"),
      ("file_source", "another-resource"), ("share_with", "another-recipient"),
      ("permissions", 3), ("item_type", "folder"), ("id", "still-present"),
    ] as [(String, Any)] {
      var responseRow = capturedRow
      responseRow["id"] = ""
      responseRow["file_source"] = item.id
      responseRow.removeValue(forKey: "url")
      responseRow.removeValue(forKey: "token")
      responseRow.removeValue(forKey: "password")
      responseRow[key] = value
      XCTAssertThrowsError(
        try InternalShareResponseParser.revoked(
          fixture.ocs(responseRow), grant: captured, resourceID: item.id))
    }
  }

  private func client(_ metadata: any HTTPTransport, _ actions: any HTTPTransport)
    -> InternalSharesClient
  {
    InternalSharesClient(
      account: fixture.account, metadataTransport: metadata, actionTransport: actions)
  }
}
