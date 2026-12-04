import Foundation
import XCTest

@testable import RaiunCore

final class ServerNotificationDismissalClientTests: XCTestCase {
  func testOneOrExplicitSelectedIDsUseFreshSameAccountInboxThenOneCanonicalDelete() async throws {
    for chosen in [["42"], ["9007199254740993", "é", "e\u{0301}"]] {
      let transport = SearchFixtureTransport([
        try NotificationDismissalFixtures.inbox(chosen + ["unselected"]),
        HTTPResponse(status: 200, body: Data()),
      ])
      let receipt = try await NotificationDismissalFixtures.client(transport).dismiss(
        NotificationDismissalFixtures.selection(chosen),
        credential: NotificationDismissalFixtures.credential)
      XCTAssertEqual(receipt.accountID, NotificationDismissalFixtures.account.id)
      XCTAssertEqual(receipt.server, NotificationDismissalFixtures.account.server)
      XCTAssertEqual(receipt.ids.map { Data($0.utf8) }, chosen.map { Data($0.utf8) })
      XCTAssertEqual(receipt.description, "ServerNotificationDismissalReceipt(<redacted>)")
      let requests = await transport.recorded()
      let bounds = await transport.recordedBounds()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "DELETE"])
      XCTAssertEqual(bounds, [2_097_152, 16_384])
      XCTAssertEqual(requests[0].url, requests[1].url)
      XCTAssertEqual(
        requests[1].url?.absoluteString,
        "https://notifications.example.test/install/ocs/v2.php/apps/notifications/api/v1/notifications"
      )
      let expected = try JSONSerialization.data(
        withJSONObject: ["ids": chosen], options: .sortedKeys)
      XCTAssertEqual(requests[1].httpBody, expected)
      XCTAssertNil(requests[0].httpBody)
      XCTAssertFalse(requests[1].httpShouldHandleCookies)
      XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Content-Type"), "application/json")
      XCTAssertEqual(requests[1].value(forHTTPHeaderField: "OCS-APIRequest"), "true")
      XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer fixture-only")
      XCTAssertNil(requests[1].value(forHTTPHeaderField: "If-Match"))
    }
  }

  func testEmptyDuplicateInvalidGlobalOrOversizedSelectionCannotEvenReadInbox() async throws {
    let invalid = [
      [], [""], [" "], ["a\n"], ["42", "42"], ["deprovision"],
      ["42", "deprovision"], [String(repeating: "a", count: 1_025)],
      Array(repeating: "42", count: 10_001),
      (0..<300).map { String(repeating: "a", count: 1_000) + "\($0)" },
    ]
    for ids in invalid {
      let transport = SearchFixtureTransport([])
      let selection = NotificationDismissalFixtures.selection(ids)
      do {
        _ = try await NotificationDismissalFixtures.client(transport).dismiss(
          selection, credential: NotificationDismissalFixtures.credential)
        XCTFail("Invalid selection entered inbox or clear-all")
      } catch { XCTAssertEqual(error as? ServerNotificationDismissalError, .invalidSelection) }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
      XCTAssertEqual(selection.debugDescription, "ServerNotificationDismissalSelection(<redacted>)")
    }
  }

  func testSelectionAccountAndServerMustMatchExactClientIdentityBeforeRead() async throws {
    let original = NotificationDismissalFixtures.account
    for account in [
      CloudAccount(id: "other-account", server: original.server, displayName: "Other"),
      CloudAccount(
        id: original.id, server: URL(string: "https://foreign.example.test/install")!,
        displayName: "Other"),
      CloudAccount(
        id: original.id, server: original.server.appendingPathComponent("different"),
        displayName: "Other"),
    ] {
      let transport = SearchFixtureTransport([])
      do {
        _ = try await NotificationDismissalFixtures.client(transport).dismiss(
          NotificationDismissalFixtures.selection(["42"], account: account),
          credential: NotificationDismissalFixtures.credential)
        XCTFail("Selection crossed its account boundary")
      } catch { XCTAssertEqual(error as? ServerNotificationDismissalError, .invalidSelection) }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
    let account = CloudAccount(id: "é", server: original.server, displayName: "Synthetic")
    let selectionAccount = CloudAccount(
      id: "e\u{0301}", server: original.server, displayName: "Synthetic")
    let transport = SearchFixtureTransport([])
    do {
      _ = try await ServerNotificationDismissalClient(
        account: account, inboxTransport: transport, dismissalTransport: transport
      ).dismiss(
        NotificationDismissalFixtures.selection(["42"], account: selectionAccount),
        credential: NotificationDismissalFixtures.credential)
      XCTFail("Account ID normalized across its boundary")
    } catch { XCTAssertEqual(error as? ServerNotificationDismissalError, .invalidSelection) }
  }

  func testMissingPartialOrUnicodeEquivalentRosterNeverDismissesAnySelection() async throws {
    for (chosen, current) in [
      (["42"], ["other"]), (["42", "43"], ["42"]), (["é"], ["e\u{0301}"]), (["42"], []),
    ] {
      let transport = SearchFixtureTransport([try NotificationDismissalFixtures.inbox(current)])
      do {
        _ = try await NotificationDismissalFixtures.client(transport).dismiss(
          NotificationDismissalFixtures.selection(chosen),
          credential: NotificationDismissalFixtures.credential)
        XCTFail("Stale selection was partially dismissed")
      } catch {
        XCTAssertEqual(error as? ServerNotificationDismissalError, .staleSelection)
        XCTAssertTrue((error as? ServerNotificationDismissalError)?.requiresRefresh == true)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }
  }

  func testFreshMalformedRosterOrReadErrorNeverEntersDelete() async throws {
    for response in [
      try NotificationDismissalFixtures.inbox(["42", "42"]),
      HTTPResponse(
        status: 200, body: Data("{\"ocs\":{\"meta\":{\"statuscode\":403},\"data\":null}}".utf8)),
      HTTPResponse(status: 200, body: Data()), HTTPResponse(status: 302, body: Data()),
      HTTPResponse(
        status: 200, body: try NotificationDismissalFixtures.inbox(["42"]).body,
        contentRange: "bytes 0-1/2"),
    ] {
      let transport = SearchFixtureTransport([response])
      do {
        _ = try await NotificationDismissalFixtures.client(transport).dismiss(
          NotificationDismissalFixtures.selection(["42"]),
          credential: NotificationDismissalFixtures.credential)
        XCTFail("Invalid fresh roster authorized dismissal")
      } catch { XCTAssertTrue(error is CloudError || error is ServerNotificationsError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }
  }

  func testCancellationAtEachBoundaryRefusesKnownOrUncertainOutcomeWithoutRetry() async throws {
    let selected = NotificationDismissalFixtures.selection(["42"])
    let credential = NotificationDismissalFixtures.credential
    for cancelAt in 0...2 {
      let transport = SearchFixtureTransport(
        [
          try NotificationDismissalFixtures.inbox(["42"]), HTTPResponse(status: 200, body: Data()),
        ], cancelAtRequest: cancelAt)
      let client = NotificationDismissalFixtures.client(transport)
      let task = Task { @Sendable in
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await client.dismiss(selected, credential: credential)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled dismissal returned a receipt")
      } catch {
        if cancelAt == 2 {
          XCTAssertEqual(error as? ServerNotificationDismissalError, .outcomeUncertain)
        } else {
          XCTAssertTrue(error is CancellationError)
        }
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
  }

  func testEveryEnteredDeleteRefusalOrMalformedAcknowledgementIsUncertainAndNeverRetried()
    async throws
  {
    let invalid =
      [
        HTTPResponse(status: 200, body: Data(" ".utf8)),
        HTTPResponse(status: 200, body: try NotificationDismissalFixtures.inbox([]).body),
        HTTPResponse(status: 200, body: Data(), contentRange: "bytes 0-1/2"),
      ]
      + [201, 204, 206, 302, 400, 401, 403, 404, 409, 429, 500].map {
        HTTPResponse(status: $0, body: Data("private-response-secret".utf8))
      }
    for response in invalid {
      let transport = SearchFixtureTransport([
        try NotificationDismissalFixtures.inbox(["42"]), response,
      ])
      do {
        _ = try await NotificationDismissalFixtures.client(transport).dismiss(
          NotificationDismissalFixtures.selection(["42"]),
          credential: NotificationDismissalFixtures.credential)
        XCTFail("Unverified dismissal became success")
      } catch {
        XCTAssertEqual(error as? ServerNotificationDismissalError, .outcomeUncertain)
        XCTAssertTrue((error as? ServerNotificationDismissalError)?.requiresRefresh == true)
        XCTAssertFalse(String(describing: error).contains("private-response-secret"))
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "DELETE"])
    }
    let failed = SearchFixtureTransport([try NotificationDismissalFixtures.inbox(["42"])])
    do {
      _ = try await NotificationDismissalFixtures.client(failed).dismiss(
        NotificationDismissalFixtures.selection(["42"]),
        credential: NotificationDismissalFixtures.credential)
      XCTFail("Lost response became success")
    } catch { XCTAssertEqual(error as? ServerNotificationDismissalError, .outcomeUncertain) }
    let requests = await failed.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "DELETE"])
  }
}
