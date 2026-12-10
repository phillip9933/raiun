import Foundation
import XCTest

@testable import RaiunCore

private actor ItemSharingTransport: HTTPTransport {
  private var replies: [HTTPResponse]
  private var requests: [URLRequest] = []
  private var bounds: [Int] = []
  private let cancelAt: Int?

  init(_ replies: [HTTPResponse], cancelAt: Int? = nil) {
    self.replies = replies
    self.cancelAt = cancelAt
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    if requests.count == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
    guard !replies.isEmpty else { throw CloudError.network }
    return replies.removeFirst()
  }

  func recorded() -> [URLRequest] { requests }
  func limits() -> [Int] { bounds }
}

final class ItemSharingClientTests: XCTestCase {
  private let fixture = ItemSharingFixtures.self

  func testAccountInventoryUsesUnfilteredOCSAndReturnsDisplayMetadataOnly() async throws {
    // The unfiltered Reva OCS response combines individual grants and public links.
    let shares: [[String: Any]] = [
      [
        "id": "wire-user-grant", "share_type": 0, "item_source": "personal-item",
        "path": "/Plan.txt", "share_with": "wire-user-id",
        "share_with_displayname": "Synthetic User",
        "share_with_user_type": 0,
      ],
      [
        "id": "wire-group-grant", "share_type": "1", "file_source": "project-item",
        "path": "/Specs", "share_with_displayname": "Synthetic Group",
      ],
      [
        "id": "wire-link-grant", "share_type": 3, "item_source": "project-item", "path": "/Specs",
        "name": "Read-only link", "share_with": "***redacted***",
        "share_with_displayname": "***redacted***", "expiration": "2027-02-01",
        "url": "https://cloud.example.test/s/synthetic-link-token", "token": "synthetic-link-token",
        "password": "synthetic-link-password",
      ],
      ["id": "wire-federated-grant", "share_type": 6, "path": "/Federated.txt"],
    ]
    let response = fixture.ocs(shares, extraMeta: ["totalitems": "4"])
    let transport = ItemSharingTransport([fixture.capability(), response])
    let inventory = try await ItemSharingClient(account: fixture.account, transport: transport)
      .accountInventory(credential: fixture.credential)

    XCTAssertEqual(inventory.accountID, fixture.account.id)
    XCTAssertEqual(inventory.server, fixture.server)
    XCTAssertEqual(inventory.rows.map(\.kind), [.user, .group, .publicLink, .unsupported(6)])
    XCTAssertEqual(inventory.rows.map(\.path), ["/Plan.txt", "/Specs", "/Specs", "/Federated.txt"])
    XCTAssertEqual(
      inventory.rows.map(\.recipientName), ["Synthetic User", "Synthetic Group", nil, nil])
    XCTAssertEqual(inventory.rows[2].label, "Read-only link")
    XCTAssertEqual(inventory.rows[2].expiration, "2027-02-01")
    XCTAssertEqual(inventory.rows.map(\.canOpenDetails), [true, true, true, false])
    XCTAssertEqual(Set(inventory.rows.map(\.id)).count, 4)
    let description = String(reflecting: inventory)
    let privateValues = [
      "synthetic-link-token", "synthetic-link-password", "wire-link-grant",
      "wire-user-id", "project-item", "***redacted***",
    ]
    for value in privateValues {
      XCTAssertFalse(description.contains(value))
    }

    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
    let request = try XCTUnwrap(requests.last)
    let parts = try XCTUnwrap(
      URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
    XCTAssertEqual(parts.path, "/ocs/v2.php/apps/files_sharing/api/v1/shares")
    XCTAssertEqual(parts.queryItems, [URLQueryItem(name: "format", value: "json")])
    XCTAssertFalse(request.httpShouldHandleCookies)
    XCTAssertEqual(request.value(forHTTPHeaderField: "OCS-APIRequest"), "true")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    let limits = await transport.limits()
    XCTAssertEqual(
      limits, [ItemSharingClient.maximumCapabilityBytes, ItemSharingClient.maximumShareBytes])
  }

  func testAccountInventoryDropsUnsafeOptionalMetadataWithoutLosingKnownRows() async throws {
    let shares: [[String: Any]] = [
      [
        "id": "1", "share_type": 0, "path": "/Private\u{0000}file",
        "share_with_displayname": ["unexpected object"],
        "expiration": String(repeating: "x", count: 129),
      ],
      [
        "id": "2", "share_type": 3, "path": "/synthetic-wire-password",
        "name": "Echo of synthetic-wire-token", "expiration": "https://cloud.example.test/s/secret",
        "token": "synthetic-wire-token", "password": "synthetic-wire-password",
      ],
    ]
    let transport = ItemSharingTransport([fixture.capability(), fixture.ocs(shares)])
    let inventory = try await ItemSharingClient(account: fixture.account, transport: transport)
      .accountInventory(credential: fixture.credential)
    XCTAssertEqual(inventory.rows.map(\.kind), [.user, .publicLink])
    for row in inventory.rows {
      XCTAssertNil(row.path)
      XCTAssertNil(row.recipientName)
      XCTAssertNil(row.label)
      XCTAssertNil(row.expiration)
    }
  }

  func testAccountInventoryDetailsRevalidatesExactIdentityAmongSameNameRows() async throws {
    let selected = fixture.share(id: "share-selected", source: "resource-selected")
    var sameName = fixture.share(id: "share-other", source: "resource-other")
    sameName["path"] = "/Plan.txt"
    let original = ItemSharingTransport([fixture.capability(), fixture.ocs([selected, sameName])])
    let inventory = try await ItemSharingClient(account: fixture.account, transport: original)
      .accountInventory(credential: fixture.credential)
    let row = try XCTUnwrap(inventory.rows.first { $0.canOpenDetails })

    var changed = fixture.share(id: "share-selected", source: "resource-selected")
    changed["path"] = "/Renamed.txt"
    changed["permissions"] = 3
    let refreshed = ItemSharingTransport([
      fixture.capability(), fixture.ocs([sameName, changed]),
    ])
    let details = try await ItemSharingClient(account: fixture.account, transport: refreshed)
      .accountInventoryDetails(for: row, in: inventory, credential: fixture.credential) {}

    XCTAssertEqual(details.row.path, "/Renamed.txt")
    XCTAssertEqual(details.row.recipientName, "Synthetic Person")
    XCTAssertEqual(details.permissions, .recognizedBits(3))
    XCTAssertFalse(details.row.canOpenDetails)
    let description = String(reflecting: details)
    for privateValue in [
      "share-selected", "resource-selected", "private-public-token", "private-password",
    ] {
      XCTAssertFalse(description.contains(privateValue))
    }
    let requests = await refreshed.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
    XCTAssertTrue(requests.allSatisfy { $0.httpBody == nil })
  }

  func testAccountInventoryDetailsRejectsChangedOrRevokedIdentity() async throws {
    let originalRow = fixture.share(id: "share-selected", source: "resource-selected")
    let originalTransport = ItemSharingTransport([fixture.capability(), fixture.ocs([originalRow])])
    let inventory = try await ItemSharingClient(
      account: fixture.account, transport: originalTransport
    )
    .accountInventory(credential: fixture.credential)
    let row = try XCTUnwrap(inventory.rows.first)

    let changedResource = fixture.share(id: "share-selected", source: "resource-replaced")
    let changedTransport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([changedResource]),
    ])
    do {
      _ = try await ItemSharingClient(account: fixture.account, transport: changedTransport)
        .accountInventoryDetails(for: row, in: inventory, credential: fixture.credential) {}
      XCTFail("A reused share ID with a different resource was accepted.")
    } catch {
      XCTAssertEqual(error as? ItemSharingError, .inventoryRowUnavailable)
    }

    let revokedTransport = ItemSharingTransport([fixture.capability(), fixture.ocs([])])
    do {
      _ = try await ItemSharingClient(account: fixture.account, transport: revokedTransport)
        .accountInventoryDetails(for: row, in: inventory, credential: fixture.credential) {}
      XCTFail("A revoked share was accepted.")
    } catch {
      XCTAssertEqual(error as? ItemSharingError, .inventoryRowUnavailable)
    }
  }

  func testReviewedAccountDetailsExposeRevokeOnlyForExactDirectRecipients() async throws {
    var user = fixture.share(id: "user-grant", source: "user-resource")
    user["share_with_user_type"] = 0
    var legacyGuest = fixture.share(id: "guest-grant", source: "guest-resource")
    legacyGuest["share_with_user_type"] = 1
    var group = fixture.share(id: "group-grant", source: "group-resource", type: 1)
    group["share_with"] = "synthetic-group-id"
    let inventoryTransport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([user, legacyGuest, group]),
    ])
    let inventory = try await ItemSharingClient(
      account: fixture.account, transport: inventoryTransport
    ).accountInventory(credential: fixture.credential)

    for (identifier, expected) in [
      ("user-grant", true), ("guest-grant", false),
      ("group-grant", true),
    ] {
      let row = try XCTUnwrap(
        inventory.rows.first { $0.exactIdentity?.shareID == Data(identifier.utf8) })
      let detailsTransport = ItemSharingTransport([
        fixture.capability(), fixture.ocs([user, legacyGuest, group]),
      ])
      let details = try await ItemSharingClient(
        account: fixture.account, transport: detailsTransport
      ).accountInventoryDetails(for: row, in: inventory, credential: fixture.credential) {}
      XCTAssertEqual(details.canRevoke, expected, identifier)
      XCTAssertFalse(String(reflecting: details).contains(identifier))
    }

    var missingRecipient = fixture.share(id: "missing-recipient", source: "missing-resource")
    missingRecipient.removeValue(forKey: "share_with")
    let missingTransport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([missingRecipient]),
    ])
    let missingInventory = try await ItemSharingClient(
      account: fixture.account, transport: missingTransport
    ).accountInventory(credential: fixture.credential)
    let missingRow = try XCTUnwrap(missingInventory.rows.first)
    let missingDetailsTransport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([missingRecipient]),
    ])
    let missingDetails = try await ItemSharingClient(
      account: fixture.account, transport: missingDetailsTransport
    ).accountInventoryDetails(
      for: missingRow, in: missingInventory, credential: fixture.credential
    ) {}
    XCTAssertFalse(missingDetails.canRevoke)
  }

  func testAccountGrantRevokePreflightsExactReviewedRowAndReturnsFreshInventory() async throws {
    var share = fixture.share(id: "direct/grant", source: "direct-resource")
    share["share_with_user_type"] = 0
    let readTransport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([share]), fixture.capability(), fixture.ocs([share]),
    ])
    let reader = ItemSharingClient(account: fixture.account, transport: readTransport)
    let inventory = try await reader.accountInventory(credential: fixture.credential)
    let row = try XCTUnwrap(inventory.rows.first)
    let reviewed = try await reader.accountInventoryDetails(
      for: row, in: inventory, credential: fixture.credential
    ) {}
    XCTAssertTrue(reviewed.canRevoke)

    var deleted = share
    deleted["id"] = ""
    deleted["file_source"] = "direct-resource"
    deleted.removeValue(forKey: "url")
    deleted.removeValue(forKey: "token")
    deleted.removeValue(forKey: "password")
    let revokeTransport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([share]), fixture.ocs(deleted),
      fixture.capability(), fixture.ocs([]),
    ])
    let result = try await ItemSharingClient(
      account: fixture.account, transport: revokeTransport, actionTransport: revokeTransport
    ).revokeAccountShare(reviewed, credential: fixture.credential)

    XCTAssertTrue(result.rows.isEmpty)
    let requests = await revokeTransport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "DELETE", "GET", "GET"])
    let deletion = try XCTUnwrap(requests.first { $0.httpMethod == "DELETE" })
    let deletionURL = try XCTUnwrap(deletion.url)
    let deletionComponents = try XCTUnwrap(
      URLComponents(url: deletionURL, resolvingAgainstBaseURL: false))
    XCTAssertEqual(
      deletionComponents.percentEncodedPath,
      "/ocs/v2.php/apps/files_sharing/api/v1/shares/direct%2Fgrant")
    XCTAssertEqual(deletionComponents.queryItems, [URLQueryItem(name: "format", value: "json")])
    XCTAssertNil(deletion.httpBody)
  }

  func testAccountGrantRevokeRefusesChangedVisibleMetadataBeforeMutation() async throws {
    var reviewedShare = fixture.share(id: "direct-grant", source: "direct-resource")
    reviewedShare["share_with_user_type"] = 0
    reviewedShare["share_with_displayname"] = "caf\u{00e9}"
    let initialTransport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([reviewedShare]), fixture.capability(),
      fixture.ocs([reviewedShare]),
    ])
    let initialClient = ItemSharingClient(account: fixture.account, transport: initialTransport)
    let inventory = try await initialClient.accountInventory(credential: fixture.credential)
    let reviewed = try await initialClient.accountInventoryDetails(
      for: XCTUnwrap(inventory.rows.first), in: inventory, credential: fixture.credential
    ) {}

    for (key, value) in [
      ("path", "/Changed.txt"), ("share_with_displayname", "Changed person"),
      ("share_with_displayname", "cafe\u{0301}"),
      ("permissions", 3), ("expiration", "2028-03-04"),
    ] as [(String, Any)] {
      var changed = reviewedShare
      changed[key] = value
      let transport = ItemSharingTransport([fixture.capability(), fixture.ocs([changed])])
      do {
        _ = try await ItemSharingClient(
          account: fixture.account, transport: transport, actionTransport: transport
        ).revokeAccountShare(reviewed, credential: fixture.credential)
        XCTFail("Changed \(key) reached the revoke request")
      } catch {
        XCTAssertEqual(error as? ItemSharingError, .inventoryRowUnavailable)
      }
      let requests = await transport.recorded()
      XCTAssertFalse(requests.contains { $0.httpMethod == "DELETE" })
    }
  }

  func testAccountGrantRevokeAcceptsVerifiedEmptyRevaData() async throws {
    var share = fixture.share(id: "direct-grant", source: "direct-resource")
    share["share_with_user_type"] = 0
    let readerTransport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([share]), fixture.capability(), fixture.ocs([share]),
    ])
    let reader = ItemSharingClient(account: fixture.account, transport: readerTransport)
    let inventory = try await reader.accountInventory(credential: fixture.credential)
    let reviewed = try await reader.accountInventoryDetails(
      for: XCTUnwrap(inventory.rows.first), in: inventory, credential: fixture.credential
    ) {}
    let transport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([share]), fixture.ocs([]),
      fixture.capability(), fixture.ocs([]),
    ])

    let refreshed = try await ItemSharingClient(
      account: fixture.account, transport: transport, actionTransport: transport
    ).revokeAccountShare(reviewed, credential: fixture.credential)

    XCTAssertTrue(refreshed.rows.isEmpty)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.filter { $0.httpMethod == "DELETE" }.count, 1)
  }

  func testAccountGrantRevokeReturnsUncertainIfAFullRefreshCannotConfirmAbsence() async throws {
    var share = fixture.share(id: "direct-grant", source: "direct-resource")
    share["share_with_user_type"] = 0
    let initialTransport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([share]), fixture.capability(), fixture.ocs([share]),
    ])
    let initialClient = ItemSharingClient(account: fixture.account, transport: initialTransport)
    let inventory = try await initialClient.accountInventory(credential: fixture.credential)
    let reviewed = try await initialClient.accountInventoryDetails(
      for: XCTUnwrap(inventory.rows.first), in: inventory, credential: fixture.credential
    ) {}
    var deleted = share
    deleted["id"] = ""
    deleted["file_source"] = "direct-resource"
    deleted.removeValue(forKey: "url")
    deleted.removeValue(forKey: "token")
    deleted.removeValue(forKey: "password")
    var retainedWithChangedResource = share
    retainedWithChangedResource["item_source"] = "reassigned-resource"
    let transport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([share]), fixture.ocs(deleted),
      fixture.capability(), fixture.ocs([retainedWithChangedResource]),
    ])
    do {
      _ = try await ItemSharingClient(
        account: fixture.account, transport: transport, actionTransport: transport
      ).revokeAccountShare(reviewed, credential: fixture.credential)
      XCTFail("A still-present grant was reported as revoked")
    } catch {
      XCTAssertEqual(error as? InternalShareError, .outcomeUncertain)
    }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.filter { $0.httpMethod == "DELETE" }.count, 1)
  }

  func testAccountInventoryDetailsRequiresCapturedAccountAndCurrentScope() async throws {
    let transport = ItemSharingTransport([fixture.capability(), fixture.ocs([fixture.share()])])
    let client = ItemSharingClient(account: fixture.account, transport: transport)
    let inventory = try await client.accountInventory(credential: fixture.credential)
    let row = try XCTUnwrap(inventory.rows.first)
    let otherAccountInventory = AccountShareInventory(
      accountID: "other-account", server: inventory.server, rows: inventory.rows)
    do {
      _ = try await client.accountInventoryDetails(
        for: row, in: otherAccountInventory, credential: fixture.credential
      ) {}
      XCTFail("A row escaped its captured account.")
    } catch {
      XCTAssertEqual(error as? ItemSharingError, .inventoryRowUnavailable)
    }

    let staleTransport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([fixture.share()]),
    ])
    do {
      _ = try await ItemSharingClient(account: fixture.account, transport: staleTransport)
        .accountInventoryDetails(for: row, in: inventory, credential: fixture.credential) {
          throw CancellationError()
        }
      XCTFail("A lost account or scene scope reached the network lookup.")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    let staleRequests = await staleTransport.recorded()
    XCTAssertTrue(staleRequests.isEmpty)
  }

  func testAccountInventoryLeavesConflictingOrMalformedSourceDisplayOnly() async throws {
    var conflict = fixture.share(id: "conflict", source: "source-a")
    conflict["file_source"] = "source-b"
    var malformed = fixture.share(id: "malformed", source: "source-a")
    malformed["item_source"] = ["unexpected": "object"]
    var differentBytes = fixture.share(id: "different-bytes", source: "caf\u{00e9}")
    differentBytes["file_source"] = "cafe\u{0301}"
    let noSource = fixture.share(id: "no-source", source: nil)
    let transport = ItemSharingTransport([
      fixture.capability(), fixture.ocs([conflict, malformed, differentBytes, noSource]),
    ])
    let inventory = try await ItemSharingClient(account: fixture.account, transport: transport)
      .accountInventory(credential: fixture.credential)
    XCTAssertEqual(inventory.rows.count, 4)
    XCTAssertEqual(inventory.rows.map(\.canOpenDetails), [false, false, false, false])
  }

  func testAccountInventoryDistinguishesEmptyFromServerFailures() async throws {
    let emptyTransport = ItemSharingTransport([fixture.capability(), fixture.ocs([])])
    let empty = try await ItemSharingClient(account: fixture.account, transport: emptyTransport)
      .accountInventory(credential: fixture.credential)
    XCTAssertTrue(empty.rows.isEmpty)

    let forbidden = ItemSharingTransport([
      fixture.capability(), fixture.ocs([], status: 403, message: "synthetic-private-message"),
    ])
    do {
      _ = try await ItemSharingClient(account: fixture.account, transport: forbidden)
        .accountInventory(credential: fixture.credential)
      XCTFail("A failed OCS response became an empty inventory.")
    } catch {
      XCTAssertEqual(error as? ItemSharingError, .ocs(403))
      XCTAssertFalse(error.localizedDescription.contains("synthetic-private-message"))
    }
    let unsupported = ItemSharingTransport([fixture.capability(["api_enabled": false])])
    do {
      _ = try await ItemSharingClient(account: fixture.account, transport: unsupported)
        .accountInventory(credential: fixture.credential)
      XCTFail("The inventory was requested for a server without sharing support.")
    } catch {
      XCTAssertEqual(error as? ItemSharingError, .unsupported)
    }
    let requests = await unsupported.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  func testAccountInventoryRejectsPartialDuplicateAndOversizedResponses() async throws {
    let failures: [(HTTPResponse, CloudError)] = [
      (fixture.ocs([], extraMeta: ["next": "https://outside.example.test/next"]), .invalidResponse),
      (fixture.ocs([], extraMeta: ["totalitems": "1"]), .invalidResponse),
      (fixture.ocs([fixture.share(id: "same"), fixture.share(id: "same")]), .invalidResponse),
      (fixture.ocs([["id": "missing-type"]]), .invalidResponse),
      (
        HTTPResponse(
          status: 200, body: Data(repeating: 32, count: ItemSharingClient.maximumShareBytes + 1)),
        .responseTooLarge
      ),
    ]
    for (response, expected) in failures {
      let transport = ItemSharingTransport([fixture.capability(), response])
      do {
        _ = try await ItemSharingClient(account: fixture.account, transport: transport)
          .accountInventory(credential: fixture.credential)
        XCTFail("An invalid response published an account inventory.")
      } catch {
        XCTAssertEqual(error as? CloudError, expected)
      }
    }
  }

  func testAccountInventoryDoesNotPublishAfterAccountAdmissionChanges() async throws {
    for invalidatedAfter in 0...2 {
      let transport = ItemSharingTransport([fixture.capability(), fixture.ocs([])])
      let client = ItemSharingClient(account: fixture.account, transport: transport)
      do {
        _ = try await client.accountInventory(credential: fixture.credential) {
          let requests = await transport.recorded()
          guard requests.count < invalidatedAfter else { throw CancellationError() }
        }
        XCTFail("A stale account published an inventory.")
      } catch {
        XCTAssertTrue(error is CancellationError)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, invalidatedAfter)
    }
  }

  func testInspectionHydratesBeforeResourceScopedReadAndPreservesOpaqueQueryEncoding() async throws
  {
    let item = fixture.item(id: "storage$id!/A+B & ?#=%2F")
    let transport = ItemSharingTransport([
      fixture.capability(), fixture.discovery(),
      fixture.listing([
        fixture.rootRow(), fixture.row(item.url, id: item.id, name: "Fresh name.txt"),
      ]),
      fixture.ocs([fixture.share(id: "42", source: item.id)]),
    ])
    let result = try await ItemSharingClient(account: fixture.account, transport: transport)
      .inspect(item, in: fixture.space, credential: fixture.credential)
    XCTAssertEqual(result.accountID, fixture.account.id)
    XCTAssertEqual(result.server, fixture.server)
    XCTAssertEqual(result.item.id, item.id)
    XCTAssertEqual(result.item.name, "Fresh name.txt")
    XCTAssertEqual(result.item.etag, "\"current\"")
    XCTAssertEqual(result.space, fixture.space)
    XCTAssertEqual(result.rows.count, 1)
    XCTAssertEqual(result.rows.first?.association, .inspectedResource)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND", "GET"])
    let last = try XCTUnwrap(requests.last)
    let parts = try XCTUnwrap(
      URLComponents(url: try XCTUnwrap(last.url), resolvingAgainstBaseURL: false))
    XCTAssertEqual(parts.path, "/ocs/v2.php/apps/files_sharing/api/v1/shares")
    XCTAssertEqual(parts.queryItems?.map(\.name), ["format", "space"])
    XCTAssertEqual(parts.queryItems?.last?.value, item.id)
    XCTAssertTrue(parts.percentEncodedQuery?.contains("%2B") == true)
    XCTAssertTrue(parts.percentEncodedQuery?.contains("%252F") == true)
    XCTAssertFalse(parts.percentEncodedQuery?.contains("+") == true)
    XCTAssertFalse(
      parts.queryItems?.contains { ["path", "shared_with_me", "subfiles"].contains($0.name) }
        == true)
    XCTAssertTrue(
      requests.allSatisfy {
        $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token"
      })
    for request in [requests[0], last] {
      XCTAssertNil(request.httpBody)
      XCTAssertEqual(request.value(forHTTPHeaderField: "OCS-APIRequest"), "true")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
      XCTAssertNotNil(UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-ID") ?? ""))
    }
    let limits = await transport.limits()
    XCTAssertEqual(limits.first, 1_024 * 1_024)
    XCTAssertEqual(limits.last, 4 * 1_024 * 1_024)
  }

  func testOrdinaryFolderCanBeInspectedWithoutAFileOnlyMutationRule() async throws {
    let item = fixture.item(folder: true)
    let transport = ItemSharingTransport([
      fixture.capability(), fixture.discovery(),
      fixture.listing([fixture.rootRow(), fixture.row(item.url, id: item.id, folder: true)]),
      fixture.ocs([]),
    ])
    let result = try await ItemSharingClient(account: fixture.account, transport: transport)
      .inspect(item, in: fixture.space, credential: fixture.credential)
    XCTAssertTrue(result.item.isFolder)
    XCTAssertTrue(result.rows.isEmpty)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 4)
  }

  func testUnsupportedCapabilityStopsBeforeSpaceOrShareDiscovery() async throws {
    let transport = ItemSharingTransport([fixture.capability(["api_enabled": false])])
    do {
      _ = try await ItemSharingClient(account: fixture.account, transport: transport)
        .inspect(fixture.item(), in: fixture.space, credential: fixture.credential)
      XCTFail("Sharing cannot be discovered by trying a write or unsupported share request.")
    } catch {
      XCTAssertEqual(error as? ItemSharingError, .unsupported)
    }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  func testEncryptedForeignAndSpaceRootInputsNeverRequestCapabilities() async throws {
    let cases = [
      fixture.item(encrypted: true),
      fixture.item(url: URL(string: "https://other.example.test/dav/spaces/storage/Plan.txt")!),
      fixture.item(url: fixture.space.davRoot, folder: true),
      fixture.item(url: fixture.space.davRoot.appendingPathComponent("Secret.vault/Plan.txt")),
    ]
    for item in cases {
      let transport = ItemSharingTransport([])
      do {
        _ = try await ItemSharingClient(account: fixture.account, transport: transport)
          .inspect(item, in: fixture.space, credential: fixture.credential)
        XCTFail("An unadmitted item started sharing inspection.")
      } catch {
        XCTAssertTrue(error is CloudError)
      }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testChangedIdentityAndEncryptedAncestorStopBeforeFetchingShares() async throws {
    let ordinary = fixture.item()
    let folder = fixture.space.davRoot.appendingPathComponent("Private", isDirectory: true)
    let nested = fixture.item(url: folder.appendingPathComponent("Plan.txt"))
    let cases = [
      (ordinary, fixture.row(ordinary.url, id: "replacement")),
      (ordinary, fixture.row(ordinary.url, id: ordinary.id, encrypted: true)),
      (nested, fixture.row(folder, id: "folder", folder: true, encrypted: true)),
    ]
    for (item, contents) in cases {
      let transport = ItemSharingTransport([
        fixture.capability(), fixture.discovery(), fixture.listing([fixture.rootRow(), contents]),
      ])
      do {
        _ = try await ItemSharingClient(account: fixture.account, transport: transport)
          .inspect(item, in: fixture.space, credential: fixture.credential)
        XCTFail("A stale or encrypted identity reached item-sharing metadata.")
      } catch {
        XCTAssertEqual(error as? SearchHydrationError, .staleResource)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND"])
    }
  }

  func testHTTPAndOCSFailuresAreRedactedAndNeverRetried() async throws {
    for status in [302, 401, 403, 500] {
      let transport = ItemSharingTransport([
        fixture.capability(), fixture.discovery(),
        fixture.listing([fixture.rootRow(), fixture.row(fixture.item().url, id: "target")]),
        HTTPResponse(status: status, body: Data("private-server-secret".utf8)),
      ])
      do {
        _ = try await ItemSharingClient(account: fixture.account, transport: transport)
          .inspect(fixture.item(), in: fixture.space, credential: fixture.credential)
        XCTFail("An HTTP failure became sharing metadata.")
      } catch {
        XCTAssertEqual(error as? CloudError, .http(status))
        XCTAssertFalse(String(describing: error).contains("private-server-secret"))
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 4)
    }
    let transport = ItemSharingTransport([
      fixture.capability(), fixture.discovery(),
      fixture.listing([fixture.rootRow(), fixture.row(fixture.item().url, id: "target")]),
      fixture.ocs([], status: 403, message: "private-server-secret"),
    ])
    do {
      _ = try await ItemSharingClient(account: fixture.account, transport: transport)
        .inspect(fixture.item(), in: fixture.space, credential: fixture.credential)
      XCTFail("A failed OCS status became an empty successful list.")
    } catch {
      XCTAssertEqual(error as? ItemSharingError, .ocs(403))
      XCTAssertFalse(error.localizedDescription.contains("private-server-secret"))
    }
  }

  func testMockTransportCannotBypassCapabilityOrShareBodyBounds() async throws {
    for phase in [0, 3] {
      var replies = [
        fixture.capability(), fixture.discovery(),
        fixture.listing([fixture.rootRow(), fixture.row(fixture.item().url, id: "target")]),
        fixture.ocs([]),
      ]
      let bound =
        phase == 0 ? ItemSharingClient.maximumCapabilityBytes : ItemSharingClient.maximumShareBytes
      replies[phase] = HTTPResponse(status: 200, body: Data(repeating: 32, count: bound + 1))
      let transport = ItemSharingTransport(replies)
      do {
        _ = try await ItemSharingClient(account: fixture.account, transport: transport)
          .inspect(fixture.item(), in: fixture.space, credential: fixture.credential)
        XCTFail("An oversized response bypassed the declared adapter limit.")
      } catch {
        XCTAssertEqual(error as? CloudError, .responseTooLarge)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, phase + 1)
    }
  }

  func testCancellationBeforeAndAfterEveryPhaseCannotReturnAnInspection() async throws {
    for cancelAt in 0...4 {
      let transport = ItemSharingTransport(
        [
          fixture.capability(), fixture.discovery(),
          fixture.listing([fixture.rootRow(), fixture.row(fixture.item().url, id: "target")]),
          fixture.ocs([]),
        ], cancelAt: cancelAt)
      let client = ItemSharingClient(account: fixture.account, transport: transport)
      let item = fixture.item()
      let space = fixture.space
      let credential = fixture.credential
      let task = Task {
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await client.inspect(item, in: space, credential: credential)
      }
      do {
        _ = try await task.value
        XCTFail("A cancelled request published sharing metadata.")
      } catch {
        XCTAssertTrue(error is CancellationError)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
  }
}

enum ItemSharingFixtures {
  static let server = URL(string: "https://cloud.example.test")!
  static var account: CloudAccount {
    CloudAccount(id: "account", server: server, displayName: "Synthetic")
  }
  static var space: CloudSpace {
    CloudSpace(
      id: "drive", name: "Personal", davRoot: server.appendingPathComponent("dav/spaces/storage"),
      rootItemID: "root")
  }
  static var credential: AccessCredential { .bearer("synthetic-token") }

  static func item(
    url: URL? = nil, id: String = "target", folder: Bool = false, encrypted: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: id, name: folder ? "Folder" : "Old name.txt",
      url: url
        ?? space.davRoot.appendingPathComponent(folder ? "Folder" : "Plan.txt", isDirectory: folder),
      isFolder: folder, size: 12, modifiedAt: nil, etag: "\"old\"", isEncryptedBoundary: encrypted)
  }

  static func capability(_ sharing: [String: Any] = ["api_enabled": true]) -> HTTPResponse {
    ocs(["capabilities": ["files_sharing": sharing]])
  }

  static func ocs(
    _ data: Any, status: Any = 100, message: String = "OK", extraMeta: [String: Any] = [:]
  ) -> HTTPResponse {
    var meta = extraMeta
    meta["statuscode"] = status
    meta["message"] = message
    return HTTPResponse(
      status: 200,
      body: try! JSONSerialization.data(withJSONObject: ["ocs": ["meta": meta, "data": data]]))
  }

  static func share(
    id: String = "42", source: String? = "target", type: Int = 0, permissions: Int = 1
  ) -> [String: Any] {
    var result: [String: Any] = [
      "id": id, "share_type": type, "permissions": permissions,
      "share_with": "recipient", "share_with_displayname": "Synthetic Person", "item_type": "file",
      "path": "/Plan.txt", "name": "A label", "expiration": "2027-02-01",
      "url": "https://cloud.example.test/s/private-public-token", "token": "private-public-token",
      "password": "private-password",
    ]
    if let source { result["item_source"] = source }
    return result
  }

  static func discovery() -> HTTPResponse {
    HTTPResponse(
      status: 200,
      body: try! JSONSerialization.data(withJSONObject: [
        "value": [
          [
            "id": space.id, "name": space.name,
            "root": ["id": space.rootItemID, "webDavUrl": space.davRoot.absoluteString],
          ]
        ]
      ]))
  }

  static func rootRow() -> String { row(space.davRoot, id: space.rootItemID, folder: true) }

  static func listing(_ rows: [String]) -> HTTPResponse {
    HTTPResponse(
      status: 207,
      body: Data(
        "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:v=\"ocrclone\">\(rows.joined())</d:multistatus>"
          .utf8))
  }

  static func row(
    _ url: URL, id: String, name: String? = nil, folder: Bool = false, encrypted: Bool = false
  ) -> String {
    """
    <d:response><d:href>\(escape(url.absoluteString))</d:href><d:propstat><d:prop>
    <oc:fileid>\(escape(id))</oc:fileid><oc:name>\(escape(name ?? url.lastPathComponent))</oc:name>
    <d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
    <d:getcontentlength>12</d:getcontentlength><d:getetag>&quot;current&quot;</d:getetag>
    <d:getcontenttype>\(folder ? "httpd/unix-directory" : "text/plain")</d:getcontenttype>
    <v:integrity-id>\(encrypted ? "encrypted" : "")</v:integrity-id>
    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }

  private static func escape(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "'", with: "&apos;")
  }
}
