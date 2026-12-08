#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest
  @testable import Raiun

  @MainActor
  final class InternalSharingControllerTests: XCTestCase {
    func testRealCoreSearchSelectionReadGrantAndFreshListConfirmWithoutOptimism() async throws {
      let h = try InternalSharingHarness()
      try await h.selected()
      XCTAssertEqual(h.model.page?.status, .firstPageRefineSearch)
      XCTAssertTrue(h.model.notice?.contains("First page") == true)
      h.model.create(permissions: 1, using: h.services())
      XCTAssertTrue(h.model.busy)
      XCTAssertTrue(h.model.needsRefresh)
      XCTAssertNil(h.model.selection)
      XCTAssertNil(h.model.page)
      await h.model.drain()
      XCTAssertFalse(h.model.busy)
      XCTAssertFalse(h.model.needsRefresh)
      XCTAssertEqual(h.refreshes, 1)
      XCTAssertTrue(h.model.notice?.contains("creation confirmed") == true)
      let requests = await h.transport.recorded()
      let writes = requests.filter { $0.httpMethod == "POST" }
      XCTAssertEqual(writes.count, 1)
      let body = String(decoding: try XCTUnwrap(writes.first?.httpBody), as: UTF8.self)
      var form = URLComponents()
      form.percentEncodedQuery = body
      let fields = Dictionary(uniqueKeysWithValues: form.queryItems!.map { ($0.name, $0.value!) })
      XCTAssertEqual(fields["permissions"], "1")
      XCTAssertEqual(fields["shareType"], "0")
      XCTAssertEqual(fields["shareWith"], "person")
      XCTAssertEqual(fields["space"], h.data.item.id)
    }

    func testQueryAwayAndBackRejectsOldVerifiedSelectionAndNoncooperativePage() async throws {
      let h = try InternalSharingHarness()
      let verified = try await h.search("person")
      let gate = FavoritesGate<RecipientSearchPage>()
      h.model.setQuery("person")
      h.model.search(using: h.services(search: { _ in await gate.value() }))
      try await gate.entered()
      h.model.setQuery("another")
      h.model.setQuery("person")
      XCTAssertNil(h.model.page)
      XCTAssertNil(h.model.selection)
      XCTAssertTrue(h.model.busy)
      h.model.search(using: h.services())
      await gate.release(verified)
      await h.model.drain()
      XCTAssertFalse(h.model.busy)
      XCTAssertNil(h.model.page)
      h.model.select(try XCTUnwrap(verified.recipients.first))
      h.model.create(permissions: 1, using: h.services())
      var requests = await h.transport.recorded()
      XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
      try await h.selected()
      h.model.select(try XCTUnwrap(verified.recipients.last))
      XCTAssertEqual(h.model.selection?.key, h.model.page?.recipients.first?.key)
      requests = await h.transport.recorded()
      XCTAssertEqual(requests.filter { $0.url?.path.hasSuffix("/sharees") == true }.count, 2)
    }

    func testVerifiedFolderGroupGrantPreservesPermissionBitsAndRecipientIdentity() async throws {
      let h = try InternalSharingHarness(folder: true)
      try await h.selected()
      let recipients = try XCTUnwrap(h.model.page).recipients
      XCTAssertEqual(Set(recipients.map(\.key)).count, 4)
      let group = try XCTUnwrap(recipients.first { $0.kind == .group })
      h.model.select(group)
      XCTAssertEqual(h.model.selection?.kind, .group)
      h.model.create(permissions: 31, using: h.services())
      await h.model.drain()
      XCTAssertFalse(h.model.needsRefresh)
      let inspection = try await h.inspection()
      XCTAssertEqual(inspection.rows.first?.kind, .group)
      XCTAssertEqual(inspection.rows.first?.recipientID, "person")
      XCTAssertEqual(inspection.rows.first?.permissions, .recognizedBits(31))
      let requests = await h.transport.recorded()
      let writes = requests.filter { $0.httpMethod == "POST" }
      XCTAssertEqual(writes.count, 1)
      let body = String(decoding: try XCTUnwrap(writes.first?.httpBody), as: UTF8.self)
      XCTAssertTrue(body.split(separator: "&").contains("permissions=31"))
    }

    func testFileRejectsFolderOnlyBitsAndMasksWithoutReadBeforeStartingMutation() async throws {
      let h = try InternalSharingHarness()
      try await h.selected()
      let selected = h.model.selection?.key
      let initialRequests = await h.transport.recorded()
      for invalid in [5, 9, 16, 33] {
        h.model.create(permissions: invalid, using: h.services())
        XCTAssertFalse(h.model.busy)
        XCTAssertFalse(h.model.needsRefresh)
        XCTAssertEqual(h.model.selection?.key, selected)
      }
      await h.model.drain()
      let requests = await h.transport.recorded()
      XCTAssertEqual(requests.count, initialRequests.count)
      XCTAssertEqual(h.refreshes, 0)
    }

    func testClosingIdleRecipientSearchDropsSelectionAndRejectsItsOldPage() async throws {
      let h = try InternalSharingHarness()
      try await h.selected()
      let recipient = try XCTUnwrap(h.model.selection)
      h.model.cancel()
      XCTAssertTrue(h.model.query.isEmpty)
      XCTAssertNil(h.model.page)
      XCTAssertNil(h.model.selection)
      h.model.select(recipient)
      h.model.create(permissions: 1, using: h.services())
      let requests = await h.transport.recorded()
      XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
    }

    func testUpdateRequiresAFreshMatchingPermissionsRecordAfterAcknowledgement() async throws {
      let h = try InternalSharingHarness()
      await h.transport.setGrant(InternalSharingGrant(mask: 3))
      let inspection = try await h.inspection()
      let current = try XCTUnwrap(inspection.rows.first)
      h.refreshFails = true
      h.model.update(current, permissions: 19, using: h.services())
      XCTAssertTrue(h.model.needsRefresh)
      await h.model.drain()
      XCTAssertTrue(h.model.needsRefresh)
      await h.transport.setGrant(InternalSharingGrant(recipient: "different", mask: 19))
      h.model.observedRefresh(try await h.inspection())
      XCTAssertTrue(h.model.needsRefresh)
      await h.transport.setGrant(InternalSharingGrant(mask: 19))
      h.model.observedRefresh(try await h.inspection())
      XCTAssertFalse(h.model.needsRefresh)
      let writes = await h.transport.recorded().filter { $0.httpMethod == "PUT" }
      XCTAssertEqual(writes.count, 1)
      XCTAssertEqual(writes.first?.httpBody, Data("permissions=19".utf8))
    }

    func testFailedRefreshKeepsAcknowledgementAndRejectsWrongGrantDespiteSameShareID() async throws
    {
      let h = try InternalSharingHarness()
      try await h.selected()
      h.refreshFails = true
      h.model.create(permissions: 19, using: h.services())
      await h.model.drain()
      XCTAssertTrue(h.model.needsRefresh)
      XCTAssertTrue(h.model.notice?.contains("acknowledged") == true)
      h.model.create(permissions: 1, using: h.services())
      for grant in [
        InternalSharingGrant(recipient: "other", mask: 19), InternalSharingGrant(kind: 1, mask: 19),
        InternalSharingGrant(mask: 1), InternalSharingGrant(mask: 19, resource: "other-resource"),
        InternalSharingGrant(mask: 19, folder: true),
        InternalSharingGrant(id: "other-share", mask: 19),
      ] {
        await h.transport.setGrant(grant)
        h.model.observedRefresh(try await h.inspection())
        XCTAssertTrue(h.model.needsRefresh)
      }
      await h.transport.setGrant(InternalSharingGrant(mask: 19))
      h.model.observedRefresh(try await h.inspection())
      XCTAssertFalse(h.model.needsRefresh)
      let requests = await h.transport.recorded()
      XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 1)
    }

    func testUnicodeRecipientAndForeignAccountCannotReconcileMatchingShareID() async throws {
      let h = try InternalSharingHarness()
      try await h.selected(Data([0]) + Data("é".utf8))
      h.refreshFails = true
      h.model.create(permissions: 1, using: h.services())
      await h.model.drain()
      await h.transport.setGrant(InternalSharingGrant(recipient: "e\u{301}"))
      h.model.observedRefresh(try await h.inspection())
      XCTAssertTrue(h.model.needsRefresh)
      let foreign = try InternalSharingHarness()
      h.model.observedRefresh(try await foreign.inspection())
      XCTAssertTrue(h.model.needsRefresh)
      await h.transport.setGrant(InternalSharingGrant(recipient: "é"))
      h.model.observedRefresh(try await h.inspection())
      XCTAssertFalse(h.model.needsRefresh)
    }

    func testRevokeFreshDirectRowRequiresExactIDAbsenceAndPreservesOtherRows() async throws {
      let h = try InternalSharingHarness()
      await h.transport.setGrant(InternalSharingGrant())
      let previous = try await h.inspection()
      let row = try XCTUnwrap(previous.rows.first)
      XCTAssertTrue(InternalSharingController.canRevoke(row, item: h.data.item))
      h.model.revoke(row, using: h.services(refresh: { previous }))
      await h.model.drain()
      XCTAssertTrue(h.model.needsRefresh)
      await h.transport.setGrant(InternalSharingGrant(id: "other-share"))
      let refreshed = try await h.inspection()
      h.model.observedRefresh(refreshed)
      XCTAssertFalse(h.model.needsRefresh)
      XCTAssertEqual(refreshed.rows.count, 1)
      XCTAssertTrue(h.model.notice?.contains("Other shares") == true)
      let requests = await h.transport.recorded()
      XCTAssertEqual(requests.filter { $0.httpMethod == "DELETE" }.count, 1)
      for grant in [
        InternalSharingGrant(kind: 3), InternalSharingGrant(kind: 9),
        InternalSharingGrant(mask: 64), InternalSharingGrant(resource: "inherited"),
        InternalSharingGrant(folder: true),
      ] {
        await h.transport.setGrant(grant)
        let refreshed = try await h.inspection()
        let unsupported = try XCTUnwrap(refreshed.rows.first)
        XCTAssertFalse(InternalSharingController.canRevoke(unsupported, item: h.data.item))
      }
    }

    func testUncertainFailureIsRedactedAndCannotAutomaticallyRetry() async throws {
      let h = try InternalSharingHarness()
      try await h.selected()
      var attempts = 0
      let services = h.services(create: { _, _, _ in
        attempts += 1
        throw NSError(
          domain: "synthetic", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "private-recipient-and-token"])
      })
      h.model.create(permissions: 1, using: services)
      await h.model.drain()
      XCTAssertEqual(attempts, 1)
      XCTAssertTrue(h.model.needsRefresh)
      XCTAssertTrue(h.model.notice?.contains("may have changed") == true)
      XCTAssertFalse(h.model.notice?.contains("private-recipient") == true)
      h.model.create(permissions: 1, using: services)
      h.model.search(using: services)
      XCTAssertEqual(attempts, 1)
      XCTAssertFalse(h.model.busy)
      h.model.observedRefresh(try await h.inspection())
      XCTAssertFalse(h.model.needsRefresh)
    }

    func testCancelHoldsBusyUntilNoncooperativeWriteSettlesWithoutLatePublication() async throws {
      let h = try InternalSharingHarness()
      try await h.selected()
      let gate = FavoritesGate<Bool>()
      let services = h.services(create: { recipient, permissions, context in
        let acknowledged = try await h.create(recipient, permissions, context)
        _ = await gate.value()
        return acknowledged
      })
      h.model.create(permissions: 1, using: services)
      try await gate.entered()
      h.model.cancel()
      XCTAssertTrue(h.model.busy)
      XCTAssertTrue(h.model.needsRefresh)
      XCTAssertNil(h.model.selection)
      let acknowledgedList = try await h.inspection()
      h.model.revoke(try XCTUnwrap(acknowledgedList.rows.first), using: services)
      await gate.release(true)
      await h.model.drain()
      XCTAssertFalse(h.model.busy)
      XCTAssertTrue(h.model.needsRefresh)
      XCTAssertEqual(h.refreshes, 0)
      XCTAssertTrue(h.model.notice?.contains("cancelled") == true)
      let requests = await h.transport.recorded()
      XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 1)
      XCTAssertFalse(requests.contains { $0.httpMethod == "DELETE" })
      h.model.observedRefresh(try await h.inspection())
      XCTAssertFalse(h.model.needsRefresh)
    }

    func testCancelledPostAcknowledgementRefreshCannotReconcileLateResults() async throws {
      for invalidate in [false, true] {
        let h = try InternalSharingHarness()
        try await h.selected()
        let gate = FavoritesGate<Bool>()
        let services = h.services(refresh: {
          let checked = try? await h.inspection()
          XCTAssertEqual(checked?.rows.first?.id, "grant")
          _ = await gate.value()  // Deliberately finishes after cancellation.
          return checked
        })
        h.model.create(permissions: 1, using: services)
        try await gate.entered()
        XCTAssertTrue(h.model.notice?.contains("acknowledged") == true)
        if invalidate {
          h.model.invalidate()
        } else {
          h.model.cancel()
          XCTAssertTrue(h.model.notice?.contains("cancelled") == true)
        }
        let recoveryNotice = h.model.notice
        XCTAssertTrue(h.model.busy)
        XCTAssertTrue(h.model.needsRefresh)
        await gate.release(true)
        await h.model.drain()
        XCTAssertFalse(h.model.busy)
        XCTAssertTrue(h.model.needsRefresh)
        XCTAssertEqual(h.model.notice, recoveryNotice)
        let requests = await h.transport.recorded()
        XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 1)
        XCTAssertFalse(requests.contains { $0.httpMethod == "DELETE" })
        h.model.observedRefresh(try await h.inspection())
        XCTAssertEqual(h.model.needsRefresh, invalidate)
        if invalidate {
          XCTAssertNil(h.model.notice)
        } else {
          XCTAssertTrue(h.model.notice?.contains("creation confirmed") == true)
        }
      }
    }

    func testInvalidationDiscardsNoncooperativeSearchAndAcknowledgementPermanently() async throws {
      for mutation in [false, true] {
        let h = try InternalSharingHarness()
        let gate = FavoritesGate<Bool>()
        if mutation {
          try await h.selected()
          h.model.create(
            permissions: 1,
            using: h.services(create: { recipient, permissions, context in
              let ack = try await h.create(recipient, permissions, context)
              _ = await gate.value()
              return ack
            }))
        } else {
          let verified = try await h.search("person")
          h.model.setQuery("person")
          h.model.search(
            using: h.services(search: { _ in
              _ = await gate.value()
              return verified
            }))
        }
        try await gate.entered()
        h.current = false
        h.model.invalidate()
        XCTAssertTrue(h.model.busy)
        XCTAssertNil(h.model.page)
        XCTAssertNil(h.model.selection)
        h.current = true
        await gate.release(true)
        await h.model.drain()
        XCTAssertFalse(h.model.busy)
        XCTAssertNil(h.model.notice)
        XCTAssertTrue(h.model.needsRefresh)
        h.model.observedRefresh(try await h.inspection())
        h.model.search(using: h.services())
        XCTAssertNil(h.model.page)
        XCTAssertFalse(h.model.busy)
      }
    }

    func testCanBeginIsDistinctFromCurrentAndForeignPageNeverBecomesSelectable() async throws {
      let h = try InternalSharingHarness()
      h.admitted = false
      h.model.setQuery("person")
      h.model.search(using: h.services())
      XCTAssertFalse(h.model.busy)
      var requests = await h.transport.recorded()
      XCTAssertTrue(requests.isEmpty)
      h.admitted = true
      let foreign = try InternalSharingHarness()
      let foreignPage = try await foreign.search("person")
      h.model.search(using: h.services(search: { _ in foreignPage }))
      await h.model.drain()
      XCTAssertNil(h.model.page)
      h.model.select(try XCTUnwrap(foreignPage.recipients.first))
      XCTAssertNil(h.model.selection)
      // canBegin now becomes false once busy is set; ongoing work must use current.
      try await h.selected()
      h.admitted = false
      h.model.create(permissions: 1, using: h.services())
      XCTAssertFalse(h.model.busy)
      requests = await h.transport.recorded()
      XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
      h.admitted = true
      h.model.create(permissions: 1, using: h.services())
      await h.model.drain()
      XCTAssertFalse(h.model.needsRefresh)
      requests = await h.transport.recorded()
      XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 1)
    }
  }
#endif
