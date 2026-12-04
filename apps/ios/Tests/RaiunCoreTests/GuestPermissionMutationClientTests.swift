import Foundation
import XCTest

@testable import RaiunCore

final class GuestPermissionMutationClientTests: XCTestCase {
  func testFreshFileAndCanonicalFolderUpdateRoleAndExplicitlySetOrClearExpiry() async throws {
    let folder = CloudItem(
      id: "folder!node", name: "Folder",
      url: FileVersionsFixtures.space.davRoot.appendingPathComponent("Folder", isDirectory: true),
      isFolder: true, size: nil, modifiedAt: nil, etag: nil)
    let expiries: [String?] = [nil, GuestCreateFixtures.expiry]
    for item in [FileVersionsFixtures.item(), folder] {
      for expiry in expiries {
        let draft = GuestPermissionUpdateDraft(
          roleID: GuestCreateFixtures.editor, expirationDateTime: expiry)
        let response = GuestMutationFixtures.updated(
          extra: ["expirationDateTime": expiry.map { $0 as Any } ?? NSNull()])
        let transport = GuestCreateFixtureTransport(
          GuestMutationFixtures.metadata(item: item) + [response])
        let receipt = try await GuestMutationFixtures.client(transport).update(
          GuestMutationFixtures.expected(), to: draft, for: item, in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
        XCTAssertEqual(receipt.accountID, FileVersionsFixtures.account.id)
        XCTAssertEqual(receipt.server, FileVersionsFixtures.account.server)
        XCTAssertEqual(receipt.item.id, item.id)
        XCTAssertEqual(receipt.item.isFolder, item.isFolder)
        if case .update = receipt.action {} else { XCTFail("Wrong acknowledgement action") }
        XCTAssertEqual(receipt.updated?.email, "guest@example.test")
        XCTAssertEqual(receipt.updated?.roles, [draft.roleID])
        XCTAssertEqual(receipt.updated?.expirationDateTime, expiry)
        XCTAssertEqual(receipt.previous.expirationDateTime, GuestCreateFixtures.expiry)
        XCTAssertFalse(String(describing: receipt).contains("guest@example.test"))
        let (requests, bounds) = await transport.recorded()
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND", "GET", "PATCH"])
        XCTAssertEqual(bounds.last, 2 * 1_024 * 1_024)
        let request = try XCTUnwrap(requests.last)
        let target = item.isFolder ? "folder%21node" : "storage%21node%26A"
        XCTAssertEqual(
          request.url?.absoluteString,
          "https://cloud.example.test/install/graph/v1beta1/drives/graph-drive%24root/items/\(target)/permissions/guest-permission"
        )
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["roles", "expirationDateTime"])
        XCTAssertEqual(object["roles"] as? [String], [draft.roleID])
        if let expiry {
          XCTAssertEqual(object["expirationDateTime"] as? String, expiry)
        } else {
          XCTAssertTrue(object["expirationDateTime"] is NSNull)
        }
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "If-Match"))
      }
    }
  }

  func testRevokeAcknowledgesOnlyOneBodylessDeleteWithoutClaimingObservedAbsence() async throws {
    let transport = GuestCreateFixtureTransport(
      GuestMutationFixtures.metadata() + [HTTPResponse(status: 204, body: Data())])
    let receipt = try await GuestMutationFixtures.client(transport).revoke(
      GuestMutationFixtures.expected(), for: FileVersionsFixtures.item(),
      in: FileVersionsFixtures.space,
      credential: FileVersionsFixtures.credential)
    if case .revoke = receipt.action {} else { XCTFail("Wrong acknowledgement action") }
    XCTAssertNil(receipt.updated)
    XCTAssertEqual(receipt.previous.id, "guest-permission")
    let (requests, _) = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND", "GET", "DELETE"])
    XCTAssertEqual(requests.last?.url?.lastPathComponent, "guest-permission")
    XCTAssertNil(requests.last?.httpBody)
    XCTAssertNil(requests.last?.value(forHTTPHeaderField: "Content-Type"))
  }

  func testExistingUnassignableRoleCanBeChangedAwayOrRevokedButCannotBeAssigned() async throws {
    let old = ["roles": [GuestMutationFixtures.unknownRole]]
    let expected = try GuestMutationFixtures.expected(extra: old)
    for update in [true, false] {
      let transport = GuestCreateFixtureTransport(
        GuestMutationFixtures.metadata(
          listing: GuestMutationFixtures.listing(
            rows: [GuestPermissionsFixtures.guest(extra: old)]))
          + [update ? GuestMutationFixtures.updated() : HTTPResponse(status: 204, body: Data())])
      let client = GuestMutationFixtures.client(transport)
      if update {
        _ = try await client.update(
          expected, to: GuestMutationFixtures.draft,
          for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
      } else {
        _ = try await client.revoke(
          expected, for: FileVersionsFixtures.item(),
          in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, 5)
    }
    let transport = GuestCreateFixtureTransport(GuestMutationFixtures.metadata())
    do {
      _ = try await GuestMutationFixtures.client(transport).update(
        GuestMutationFixtures.expected(),
        to: GuestPermissionUpdateDraft(
          roleID: GuestMutationFixtures.unknownRole, expirationDateTime: nil),
        for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
        credential: FileVersionsFixtures.credential)
      XCTFail("Inventory role was treated as assignable")
    } catch { XCTAssertEqual(error as? GuestPermissionMutationError, .notAllowed) }
    let (requests, _) = await transport.recorded()
    XCTAssertEqual(requests.count, 4)
  }

  func testFreshExactGuestIdentityRolesAndExpiryAreRequiredBeforeEitherMutation() async throws {
    let changes: [[String: Any]] = [
      ["id": "replacement"], ["roles": [GuestCreateFixtures.editor]],
      ["expirationDateTime": NSNull()], ["expirationDateTime": "2027-02-01T12:00:00.000Z"],
      ["grantedToV2": ["user": ["id": "other@example.test", "@libre.graph.userType": "Guest"]]],
      ["grantedToV2": ["user": ["id": "Guest@example.test", "@libre.graph.userType": "Guest"]]],
      ["grantedToV2": ["user": ["id": "guest@example.test", "@libre.graph.userType": "Member"]]],
    ]
    for update in [true, false] {
      for fields in changes {
        let transport = GuestCreateFixtureTransport(
          GuestMutationFixtures.metadata(
            listing: GuestMutationFixtures.listing(rows: [
              GuestPermissionsFixtures.guest(extra: fields)
            ])))
        do {
          let client = GuestMutationFixtures.client(transport)
          let expected = try GuestMutationFixtures.expected()
          if update {
            _ = try await client.update(
              expected, to: GuestMutationFixtures.draft,
              for: FileVersionsFixtures.item(), in: FileVersionsFixtures.space,
              credential: FileVersionsFixtures.credential)
          } else {
            _ = try await client.revoke(
              expected, for: FileVersionsFixtures.item(),
              in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
          }
          XCTFail("Stale guest record was changed")
        } catch { XCTAssertEqual(error as? GuestPermissionMutationError, .stalePermission) }
        let (requests, _) = await transport.recorded()
        XCTAssertEqual(requests.count, 4)
      }
    }
  }

  func testOnlyFreshCollectionCallerActionAuthorizesManagementNotGuestGrantedActions() async throws
  {
    let key = GuestCreateFixtures.actionKey
    let invalid: [Any] = [
      NSNull(), [], [true],
      [GuestMutationFixtures.updateAction, GuestMutationFixtures.updateAction],
      ["libre.graph/driveItem/permissions/create"], ["libre.graph/driveItem/permissions/UPDATE"],
    ]
    for update in [true, false] {
      let otherAction =
        update ? GuestMutationFixtures.deleteAction : GuestMutationFixtures.updateAction
      for actions in invalid + [[otherAction]] {
        let row = GuestPermissionsFixtures.guest(extra: [
          "@libre.graph.permissions.actions": [
            GuestMutationFixtures.updateAction, GuestMutationFixtures.deleteAction,
          ]
        ])
        let transport = GuestCreateFixtureTransport(
          GuestMutationFixtures.metadata(
            listing: GuestMutationFixtures.listing(rows: [row], extra: [key: actions])))
        do {
          let client = GuestMutationFixtures.client(transport)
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
          XCTFail("Guest granted rights became caller authority")
        } catch {
          XCTAssertTrue(
            error is CloudError || (error as? GuestPermissionMutationError) == .notAllowed)
        }
        let (requests, _) = await transport.recorded()
        XCTAssertEqual(requests.count, 4)
      }
    }
  }

  func testExactUnicodePermissionBytesAndRoleOrderCannotUseEquivalentLookingRecord() async throws {
    let expected = try GuestMutationFixtures.expected(extra: ["id": "\u{00e9}"])
    let transport = GuestCreateFixtureTransport(
      GuestMutationFixtures.metadata(
        listing:
          GuestMutationFixtures.listing(rows: [
            GuestPermissionsFixtures.guest(extra: ["id": "e\u{0301}"])
          ])))
    do {
      _ = try await GuestMutationFixtures.client(transport).revoke(
        expected, for: FileVersionsFixtures.item(),
        in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      XCTFail("Unicode-normalized ID was used")
    } catch { XCTAssertEqual(error as? GuestPermissionMutationError, .stalePermission) }
    let (requests, _) = await transport.recorded()
    XCTAssertEqual(requests.count, 4)
    let roles = [GuestCreateFixtures.viewer, GuestCreateFixtures.editor]
    let reversedRow = GuestPermissionsFixtures.guest(extra: ["roles": Array(roles.reversed())])
    let reversed = GuestCreateFixtureTransport(
      GuestMutationFixtures.metadata(listing: GuestMutationFixtures.listing(rows: [reversedRow])))
    do {
      _ = try await GuestMutationFixtures.client(reversed).revoke(
        GuestMutationFixtures.expected(extra: ["roles": roles]), for: FileVersionsFixtures.item(),
        in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      XCTFail("Changed ordered role bytes were ignored")
    } catch { XCTAssertEqual(error as? GuestPermissionMutationError, .stalePermission) }
  }
}
