import Foundation
import XCTest

@testable import RaiunCore

final class GuestPermissionMutationFailureTests: XCTestCase {
  func testDisabledCapabilityAndUnadmittedOrStaleTargetNeverMutate() async throws {
    let invalid = [
      FileVersionsFixtures.item(url: URL(string: "https://foreign.invalid/Plan.txt")!),
      FileVersionsFixtures.item(url: FileVersionsFixtures.space.davRoot),
      FileVersionsFixtures.item(encrypted: true),
      FileVersionsFixtures.item(id: FileVersionsFixtures.space.rootItemID),
    ]
    for item in invalid {
      let transport = GuestCreateFixtureTransport([])
      do {
        _ = try await GuestMutationFixtures.client(transport).revoke(
          GuestMutationFixtures.expected(), for: item, in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
        XCTFail("Unadmitted scope reached discovery")
      } catch { XCTAssertTrue(error is CloudError) }
      let (requests, _) = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
    let cases = [
      [ItemSharingFixtures.capability(["api_enabled": true])],
      GuestMutationFixtures.metadata(item: FileVersionsFixtures.item(id: "replacement")),
      [
        ItemSharingFixtures.capability(["api_enabled": true, "guest_links": ["enabled": true]]),
        SearchFixtures.spaces([]),
      ],
    ]
    for replies in cases {
      let transport = GuestCreateFixtureTransport(replies)
      do {
        _ = try await GuestMutationFixtures.client(transport).update(
          GuestMutationFixtures.expected(), to: GuestMutationFixtures.draft,
          for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
        XCTFail("Unavailable or stale scope changed a guest")
      } catch { XCTAssertTrue(error is ItemSharingError || error is SearchHydrationError) }
      let (requests, _) = await transport.recorded()
      XCTAssertFalse(requests.contains { ["PATCH", "DELETE"].contains($0.httpMethod ?? "") })
    }
  }

  func testInvalidOrPreflightExpiredInputCannotDispatch() async throws {
    let drafts = [
      GuestPermissionUpdateDraft(roleID: "unknown", expirationDateTime: nil),
      GuestPermissionUpdateDraft(
        roleID: GuestCreateFixtures.viewer, expirationDateTime: "2020-01-01T00:00:00Z"),
      GuestPermissionUpdateDraft(
        roleID: GuestCreateFixtures.viewer, expirationDateTime: "2027-02-29T12:00:00Z"),
      GuestPermissionUpdateDraft(
        roleID: GuestCreateFixtures.viewer, expirationDateTime: "2027-02-01T12:00:00.123Z"),
      GuestPermissionUpdateDraft(
        roleID: GuestCreateFixtures.viewer, expirationDateTime: "2027-02-01T13:00:00+01:00"),
    ]
    for draft in drafts {
      let transport = GuestCreateFixtureTransport([])
      do {
        _ = try await GuestMutationFixtures.client(transport).update(
          GuestMutationFixtures.expected(), to: draft, for: FileVersionsFixtures.item(),
          in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTFail("Invalid input started discovery")
      } catch { XCTAssertEqual(error as? GuestPermissionMutationError, .invalidDraft) }
      let (requests, _) = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
      XCTAssertEqual(draft.description, "GuestPermissionUpdateDraft(<redacted>)")
    }
    let transport = GuestCreateFixtureTransport(GuestMutationFixtures.metadata())
    let clock = GuestCreateTestClock()
    let client = GuestPermissionMutationClient(
      account: FileVersionsFixtures.account, metadataTransport: transport,
      permissionsTransport: transport, mutationTransport: transport, now: { clock.now() })
    do {
      _ = try await client.update(
        GuestMutationFixtures.expected(),
        to: GuestPermissionUpdateDraft(
          roleID: GuestCreateFixtures.viewer, expirationDateTime: GuestCreateFixtures.expiry),
        for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
        credential: FileVersionsFixtures.credential)
      XCTFail("Input expired during preflight but still dispatched")
    } catch { XCTAssertEqual(error as? GuestPermissionMutationError, .invalidDraft) }
    let (requests, _) = await transport.recorded()
    XCTAssertEqual(requests.count, 4)
  }

  func testMalformedPermissionSegmentCannotStartDiscovery() async throws {
    let original = try GuestMutationFixtures.expected()
    for id in ["", "..", "a//b", "a/../b", "a\\b", "guest\n", String(repeating: "a", count: 4_097)]
    {
      let expected = GuestPermission(
        id: id, email: original.email, roles: original.roles,
        expirationDateTime: original.expirationDateTime)
      let transport = GuestCreateFixtureTransport([])
      do {
        _ = try await GuestMutationFixtures.client(transport).revoke(
          expected, for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
        XCTFail("Malformed permission route started discovery")
      } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      let (requests, _) = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testCancellationBeforeDispatchIsKnownButEveryEnteredMutationFailureIsUncertain() async throws
  {
    let item = FileVersionsFixtures.item()
    let space = FileVersionsFixtures.space
    let credential = FileVersionsFixtures.credential
    let draft = GuestMutationFixtures.draft
    for update in [true, false] {
      for cancelAt in 0...5 {
        let transport = GuestCreateFixtureTransport(
          GuestMutationFixtures.metadata() + [
            update ? GuestMutationFixtures.updated() : HTTPResponse(status: 204, body: Data())
          ],
          cancelAt: cancelAt)
        let client = GuestMutationFixtures.client(transport)
        let expected = try GuestMutationFixtures.expected()
        let task = Task { @Sendable in
          if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
          if update {
            return try await client.update(
              expected, to: draft, for: item, in: space, credential: credential)
          }
          return try await client.revoke(expected, for: item, in: space, credential: credential)
        }
        do {
          _ = try await task.value
          XCTFail("Cancelled mutation returned a receipt")
        } catch {
          if cancelAt == 5 {
            XCTAssertEqual(error as? GuestPermissionMutationError, .outcomeUncertain)
          } else {
            XCTAssertTrue(error is CancellationError)
          }
        }
        let (requests, _) = await transport.recorded()
        XCTAssertEqual(requests.count, cancelAt)
      }
      for failAt in [4, 5] {
        let transport = GuestCreateFixtureTransport(
          GuestMutationFixtures.metadata(), failAt: failAt)
        let client = GuestMutationFixtures.client(transport)
        do {
          if update {
            _ = try await client.update(
              GuestMutationFixtures.expected(), to: GuestMutationFixtures.draft,
              for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
              credential: FileVersionsFixtures.credential)
          } else {
            _ = try await client.revoke(
              GuestMutationFixtures.expected(), for: FileVersionsFixtures.item(),
              in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
          }
          XCTFail("Failed mutation returned a receipt")
        } catch {
          if failAt == 5 {
            XCTAssertEqual(error as? GuestPermissionMutationError, .outcomeUncertain)
          } else {
            XCTAssertEqual(error as? CloudError, .network)
          }
        }
        let (requests, _) = await transport.recorded()
        XCTAssertEqual(requests.count, failAt)
      }
    }
  }

  func testMalformedOrMismatchedPatchAcknowledgementNeverReturnsSuccessOrRetries() async throws {
    let invalid =
      [
        GuestPermissionsFixtures.json([:]),
        GuestPermissionsFixtures.json(["value": [GuestPermissionsFixtures.guest()]]),
        GuestMutationFixtures.updated(extra: ["id": "different"]),
        GuestMutationFixtures.updated(extra: ["roles": [GuestCreateFixtures.viewer]]),
        GuestMutationFixtures.updated(extra: ["expirationDateTime": GuestCreateFixtures.expiry]),
        GuestMutationFixtures.updated(extra: [
          "grantedToV2": ["user": ["id": "other@example.test", "@libre.graph.userType": "Guest"]]
        ]),
        GuestMutationFixtures.updated(extra: ["link": ["webUrl": "https://private.invalid/token"]]),
        GuestMutationFixtures.updated(extra: ["@odata.nextLink": NSNull()]),
        GuestMutationFixtures.updated(extra: ["@odata.deltaLink": "private-token"]),
        GuestMutationFixtures.updated(extra: ["error": ["message": "private-secret"]]),
        HTTPResponse(
          status: 200, body: GuestMutationFixtures.updated().body, contentRange: "bytes 0-1/2"),
        HTTPResponse(
          status: 200,
          body: Data(repeating: 32, count: GuestPermissionMutationResponse.maximumBytes + 1)),
      ]
      + [204, 302, 400, 401, 403, 404, 409, 429, 500].map {
        HTTPResponse(status: $0, body: Data("private-secret".utf8))
      }
    for response in invalid {
      let transport = GuestCreateFixtureTransport(GuestMutationFixtures.metadata() + [response])
      do {
        _ = try await GuestMutationFixtures.client(transport).update(
          GuestMutationFixtures.expected(), to: GuestMutationFixtures.draft,
          for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
        XCTFail("Unverified PATCH succeeded")
      } catch {
        XCTAssertEqual(error as? GuestPermissionMutationError, .outcomeUncertain)
        XCTAssertTrue((error as? GuestPermissionMutationError)?.requiresRefresh == true)
        XCTAssertFalse(String(describing: error).contains("private-secret"))
      }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, 5)
      XCTAssertEqual(requests.filter { $0.httpMethod == "PATCH" }.count, 1)
    }
  }

  func testDeleteRequiresEmpty204AndMalformedFreshCollectionsNeverDispatch() async throws {
    for response in [
      HTTPResponse(status: 204, body: Data("private-secret".utf8)),
      HTTPResponse(status: 204, body: Data(), contentRange: "bytes 0-1/2"),
      HTTPResponse(status: 200, body: Data()), HTTPResponse(status: 404, body: Data()),
    ] {
      let transport = GuestCreateFixtureTransport(GuestMutationFixtures.metadata() + [response])
      do {
        _ = try await GuestMutationFixtures.client(transport).revoke(
          GuestMutationFixtures.expected(), for: FileVersionsFixtures.item(),
          in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
        XCTFail("Unverified DELETE succeeded")
      } catch { XCTAssertEqual(error as? GuestPermissionMutationError, .outcomeUncertain) }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, 5)
    }
    let guest = GuestPermissionsFixtures.guest()
    for response in [
      GuestMutationFixtures.listing(rows: [guest, guest]),
      GuestMutationFixtures.listing(extra: ["@odata.nextLink": "https://private.invalid/token"]),
      GuestMutationFixtures.listing(extra: ["value": NSNull()]),
    ] {
      let transport = GuestCreateFixtureTransport(GuestMutationFixtures.metadata(listing: response))
      do {
        _ = try await GuestMutationFixtures.client(transport).revoke(
          GuestMutationFixtures.expected(), for: FileVersionsFixtures.item(),
          in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
        XCTFail("Ambiguous collection authorized DELETE")
      } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, 4)
    }
  }
}
