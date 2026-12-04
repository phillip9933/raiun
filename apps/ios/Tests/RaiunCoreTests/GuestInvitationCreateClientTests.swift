import Foundation
import XCTest

@testable import RaiunCore

final class GuestInvitationCreateClientTests: XCTestCase {
  func testFreshFileAndCanonicalFolderCreateOneExactEmailRoleAndExpiryPayload() async throws {
    let folder = CloudItem(
      id: "folder!node", name: "Folder",
      url: FileVersionsFixtures.space.davRoot.appendingPathComponent("Folder", isDirectory: true),
      isFolder: true, size: nil, modifiedAt: nil, etag: nil)
    for item in [FileVersionsFixtures.item(), folder] {
      let emptyWire =
        item.isFolder ? GuestPermissionsFixtures.emptyFolder : GuestPermissionsFixtures.emptyFile
      let preflight = HTTPResponse(status: 200, body: Data(emptyWire.utf8))
      let transport = GuestCreateFixtureTransport(
        GuestCreateFixtures.metadata(item: item, preflight: preflight) + [
          GuestCreateFixtures.created()
        ])
      let receipt = try await GuestCreateFixtures.client(transport).create(
        GuestCreateFixtures.draft, for: item, in: FileVersionsFixtures.space,
        credential: FileVersionsFixtures.credential)
      XCTAssertEqual(receipt.accountID, FileVersionsFixtures.account.id)
      XCTAssertEqual(receipt.item.id, item.id)
      XCTAssertEqual(receipt.item.isFolder, item.isFolder)
      XCTAssertEqual(receipt.permission.email, "guest@example.test")
      XCTAssertEqual(receipt.permission.roles, [GuestCreateFixtures.viewer])
      XCTAssertEqual(receipt.permission.expirationDateTime, GuestCreateFixtures.expiry)
      XCTAssertFalse(String(describing: receipt).contains("guest@example.test"))
      let (requests, bounds) = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND", "GET", "POST"])
      XCTAssertEqual(requests[3].url?.lastPathComponent, "permissions")
      XCTAssertEqual(requests[4].url?.lastPathComponent, "invite")
      let target = item.isFolder ? "folder%21node" : "storage%21node%26A"
      XCTAssertEqual(
        requests[4].url?.absoluteString,
        "https://cloud.example.test/install/graph/v1beta1/drives/graph-drive%24root/items/\(target)/invite"
      )
      XCTAssertEqual(bounds.last, 2 * 1_024 * 1_024)
      let body = try XCTUnwrap(requests[4].httpBody)
      let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
      XCTAssertEqual(Set(object.keys), ["roles", "recipients", "expirationDateTime"])
      XCTAssertEqual(object["roles"] as? [String], [GuestCreateFixtures.viewer])
      let recipients = try XCTUnwrap(object["recipients"] as? [[String: String]])
      XCTAssertEqual(recipients, [["email": "Guest@Example.TEST"]])
      XCTAssertEqual(object["expirationDateTime"] as? String, GuestCreateFixtures.expiry)
      XCTAssertFalse(requests[4].httpShouldHandleCookies)
      XCTAssertNil(requests[4].value(forHTTPHeaderField: "Cookie"))
    }
  }

  func testInvalidEmailRoleOrExpiryCannotStartDiscoveryAndInputDescriptionsAreRedacted()
    async throws
  {
    let draft = GuestCreateFixtures.draft
    let invalid = [
      GuestInvitationCreateDraft(email: "name <guest@example.test>", roleID: draft.roleID),
      GuestInvitationCreateDraft(email: "a\n@example.test", roleID: draft.roleID),
      GuestInvitationCreateDraft(
        email: String(repeating: "a", count: 65) + "@example.test", roleID: draft.roleID),
      GuestInvitationCreateDraft(email: draft.email, roleID: "unknown"),
      GuestInvitationCreateDraft(
        email: draft.email, roleID: draft.roleID, expirationDateTime: "2020-02-01T12:00:00Z"),
      GuestInvitationCreateDraft(
        email: draft.email, roleID: draft.roleID, expirationDateTime: "2027-02-29T12:00:00Z"),
      GuestInvitationCreateDraft(
        email: draft.email, roleID: draft.roleID, expirationDateTime: "2027-02-01T12:00:00.123Z"),
      GuestInvitationCreateDraft(
        email: draft.email, roleID: draft.roleID, expirationDateTime: "2027-02-01T13:00:00+01:00"),
    ]
    for draft in invalid {
      let transport = GuestCreateFixtureTransport([])
      do {
        _ = try await GuestCreateFixtures.client(transport).create(
          draft, for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
        XCTFail("Invalid sender input reached discovery")
      } catch { XCTAssertEqual(error as? GuestInvitationCreateError, .invalidDraft) }
      let (requests, _) = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
      XCTAssertEqual(draft.description, "GuestInvitationCreateDraft(<redacted>)")
      XCTAssertEqual(draft.debugDescription, draft.description)
    }
  }

  func testFreshActionAdvertisementAndAssignableRoleAreBothRequiredWithoutPost() async throws {
    let action = GuestCreateFixtures.actionKey
    let responses = [
      GuestPermissionsFixtures.response(),
      GuestCreateFixtures.preflight(extra: [action: NSNull()]),
      GuestCreateFixtures.preflight(extra: [action: [true]]),
      GuestCreateFixtures.preflight(extra: [action: []]),
      GuestCreateFixtures.preflight(extra: [action: ["libre.graph/driveItem/permissions/read"]]),
      GuestCreateFixtures.preflight(extra: [
        action: [GuestCreateFixtures.createAction, GuestCreateFixtures.createAction]
      ]),
      GuestCreateFixtures.preflight(extra: [
        GuestPermissionsFixtures.roleKey: [
          ["id": GuestCreateFixtures.editor, "displayName": "Can edit"]
        ]
      ]),
    ]
    for response in responses {
      let transport = GuestCreateFixtureTransport(GuestCreateFixtures.metadata(preflight: response))
      do {
        _ = try await GuestCreateFixtures.client(transport).create(
          GuestCreateFixtures.draft, for: FileVersionsFixtures.item(),
          in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTFail("A stale role or missing action was used as write authority")
      } catch {
        XCTAssertTrue(error is CloudError || (error as? GuestInvitationCreateError) == .notAllowed)
      }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, 4)
      XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
    }
  }

  func testExistingCanonicalGuestAndDisabledCapabilityCannotCauseInvitation() async throws {
    let rows = [GuestPermissionsFixtures.guest(email: "guest@example.test")]
    let existing = GuestCreateFixtureTransport(
      GuestCreateFixtures.metadata(preflight: GuestCreateFixtures.preflight(rows: rows)))
    do {
      _ = try await GuestCreateFixtures.client(existing).create(
        GuestCreateFixtures.draft, for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
        credential: FileVersionsFixtures.credential)
      XCTFail("Existing canonical guest was invited again")
    } catch {
      XCTAssertEqual(error as? GuestInvitationCreateError, .alreadyInvited)
      XCTAssertTrue((error as? GuestInvitationCreateError)?.requiresRefresh == true)
    }
    let (requests, _) = await existing.recorded()
    XCTAssertEqual(requests.count, 4)
    let disabled = GuestCreateFixtureTransport([
      ItemSharingFixtures.capability(["api_enabled": true])
    ])
    do {
      _ = try await GuestCreateFixtures.client(disabled).create(
        GuestCreateFixtures.draft, for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
        credential: FileVersionsFixtures.credential)
      XCTFail("Guest support was inferred from ordinary sharing")
    } catch { XCTAssertEqual(error as? ItemSharingError, .unsupported) }
    let (disabledRequests, _) = await disabled.recorded()
    XCTAssertEqual(disabledRequests.count, 1)
    let other = GuestPermissionsFixtures.guest(email: "other@example.test")
    let collision = GuestCreateFixtureTransport(
      GuestCreateFixtures.metadata(preflight: GuestCreateFixtures.preflight(rows: [other])) + [
        GuestCreateFixtures.created()
      ])
    do {
      _ = try await GuestCreateFixtures.client(collision).create(
        GuestCreateFixtures.draft, for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
        credential: FileVersionsFixtures.credential)
      XCTFail("An existing unrelated permission ID cannot become a new invitation receipt")
    } catch { XCTAssertEqual(error as? GuestInvitationCreateError, .outcomeUncertain) }
    let (collisionRequests, _) = await collision.recorded()
    XCTAssertEqual(collisionRequests.count, 5)
  }

  func testForeignRootEncryptedAndStaleSpaceOrItemNeverPost() async throws {
    let item = FileVersionsFixtures.item()
    let foreign = FileVersionsFixtures.item(url: URL(string: "https://foreign.invalid/Plan.txt")!)
    for target in [
      foreign, FileVersionsFixtures.item(url: FileVersionsFixtures.space.davRoot),
      FileVersionsFixtures.item(encrypted: true),
    ] {
      let transport = GuestCreateFixtureTransport([])
      do {
        _ = try await GuestCreateFixtures.client(transport).create(
          GuestCreateFixtures.draft, for: target, in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
        XCTFail("An unadmitted target reached metadata")
      } catch { XCTAssertTrue(error is CloudError) }
      let (requests, _) = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
    for replies in [
      GuestCreateFixtures.metadata(item: FileVersionsFixtures.item(id: "replacement")),
      [
        ItemSharingFixtures.capability(["api_enabled": true, "guest_links": ["enabled": true]]),
        SearchFixtures.spaces([]),
      ],
    ] {
      let transport = GuestCreateFixtureTransport(replies)
      do {
        _ = try await GuestCreateFixtures.client(transport).create(
          GuestCreateFixtures.draft, for: item, in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
        XCTFail("Stale target reached POST")
      } catch { XCTAssertTrue(error is SearchHydrationError) }
      let (requests, _) = await transport.recorded()
      XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
    }
  }

  func testCancellationAndFailureBeforePostRemainKnownButEveryEnteredPostFailureIsUncertain()
    async throws
  {
    for cancelAt in 0...5 {
      let transport = GuestCreateFixtureTransport(
        GuestCreateFixtures.metadata() + [GuestCreateFixtures.created()], cancelAt: cancelAt)
      let client = GuestCreateFixtures.client(transport)
      let task = Task {
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await client.create(
          GuestCreateFixtures.draft, for: FileVersionsFixtures.item(),
          in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled create returned a receipt")
      } catch {
        if cancelAt == 5 {
          XCTAssertEqual(error as? GuestInvitationCreateError, .outcomeUncertain)
        } else {
          XCTAssertTrue(error is CancellationError)
        }
      }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
    for failAt in [4, 5] {
      let transport = GuestCreateFixtureTransport(
        GuestCreateFixtures.metadata() + [GuestCreateFixtures.created()], failAt: failAt)
      do {
        _ = try await GuestCreateFixtures.client(transport).create(
          GuestCreateFixtures.draft, for: FileVersionsFixtures.item(),
          in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTFail("Transport failure returned a receipt")
      } catch {
        if failAt == 5 {
          XCTAssertEqual(error as? GuestInvitationCreateError, .outcomeUncertain)
        } else {
          XCTAssertEqual(error as? CloudError, .network)
        }
      }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, failAt)
    }
  }

  func testNonSuccessOrMalformedPostNeverRetriesOrBecomesEmptySuccess() async throws {
    let malformed: [HTTPResponse] = [
      GuestPermissionsFixtures.json([:]), GuestPermissionsFixtures.json(["value": NSNull()]),
      GuestPermissionsFixtures.json(["value": []]),
      GuestPermissionsFixtures.json([
        "value": [GuestPermissionsFixtures.guest(), GuestPermissionsFixtures.guest()]
      ]),
      GuestCreateFixtures.created(extra: ["roles": [GuestCreateFixtures.editor]]),
      GuestPermissionsFixtures.json([
        "value": [GuestPermissionsFixtures.guest(email: "other@example.test")]
      ]),
      GuestCreateFixtures.created(extra: ["expirationDateTime": NSNull()]),
      GuestCreateFixtures.created(extra: ["expirationDateTime": "2027-02-01T12:00:01Z"]),
      GuestCreateFixtures.created(extra: ["link": ["webUrl": "https://private.invalid/token"]]),
      GuestPermissionsFixtures.json([
        "value": [GuestPermissionsFixtures.guest()],
        "@odata.nextLink": "https://private.invalid/token",
      ]),
      HTTPResponse(
        status: 200, body: GuestCreateFixtures.created().body, contentRange: "bytes 0-1/2"),
      HTTPResponse(
        status: 200,
        body: Data(repeating: 32, count: GuestInvitationCreateResponse.maximumBytes + 1)),
    ]
    let statuses = [302, 400, 401, 403, 404, 409, 429, 500].map {
      HTTPResponse(status: $0, body: Data("private-response-secret".utf8))
    }
    for response in malformed + statuses {
      let transport = GuestCreateFixtureTransport(GuestCreateFixtures.metadata() + [response])
      do {
        _ = try await GuestCreateFixtures.client(transport).create(
          GuestCreateFixtures.draft, for: FileVersionsFixtures.item(),
          in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTFail("Unverified POST returned success")
      } catch {
        XCTAssertEqual(error as? GuestInvitationCreateError, .outcomeUncertain)
        XCTAssertTrue((error as? GuestInvitationCreateError)?.requiresRefresh == true)
        XCTAssertFalse(String(describing: error).contains("private-response-secret"))
        XCTAssertFalse(error.localizedDescription.contains("private.invalid"))
      }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, 5)
      XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 1)
    }
  }

  func testOmittedExpiryPayloadRetainsServerAppliedExpiryWithoutClaimingNoExpiry() async throws {
    let draft = GuestInvitationCreateDraft(
      email: "guest@example.test", roleID: GuestCreateFixtures.viewer)
    let transport = GuestCreateFixtureTransport(
      GuestCreateFixtures.metadata() + [GuestCreateFixtures.created()])
    let receipt = try await GuestCreateFixtures.client(transport).create(
      draft, for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
      credential: FileVersionsFixtures.credential)
    XCTAssertEqual(receipt.permission.expirationDateTime, GuestCreateFixtures.expiry)
    let (requests, _) = await transport.recorded()
    let object = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: requests.last!.httpBody!) as? [String: Any])
    XCTAssertEqual(Set(object.keys), ["roles", "recipients"])
  }

  func testExpiryThatPassesBeforeDiscoveryButExpiresDuringPreflightCannotPost() async throws {
    let transport = GuestCreateFixtureTransport(GuestCreateFixtures.metadata())
    let clock = GuestCreateTestClock()
    let client = GuestInvitationCreateClient(
      account: FileVersionsFixtures.account, metadataTransport: transport,
      permissionsTransport: transport, createTransport: transport, now: { clock.now() })
    do {
      _ = try await client.create(
        GuestCreateFixtures.draft, for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
        credential: FileVersionsFixtures.credential)
      XCTFail("Expired input reached POST after a fresh read")
    } catch { XCTAssertEqual(error as? GuestInvitationCreateError, .invalidDraft) }
    let (requests, _) = await transport.recorded()
    XCTAssertEqual(requests.count, 4)
    XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
  }
}
