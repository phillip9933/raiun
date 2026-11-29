#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class PublicLinksControllerTests: XCTestCase {
    func testCreateAcknowledgementRequiresMatchingRefreshedShareAndNeverCopiesAutomatically() async
    {
      let h = Harness()
      h.refreshed = h.inspection([h.row()])
      h.model.create(h.draft, using: h.services())
      await settled(h.model)
      XCTAssertEqual(h.creates, 1)
      XCTAssertEqual(h.refreshes, 1)
      XCTAssertEqual(h.copies, 0)
      XCTAssertFalse(h.model.needsRefresh)
      XCTAssertTrue(h.model.notice?.contains("Link created") == true)
    }

    func testFailedRefreshKeepsAcknowledgementAndBlocksRepeatedMutationUntilVerified() async {
      let h = Harness()
      h.model.create(h.draft, using: h.services())
      await settled(h.model)
      XCTAssertTrue(h.model.needsRefresh)
      XCTAssertTrue(h.model.notice?.contains("acknowledged") == true)
      h.model.create(h.draft, using: h.services())
      XCTAssertEqual(h.creates, 1)
      h.model.observedRefresh(h.inspection([]))
      XCTAssertTrue(h.model.needsRefresh)
      h.model.observedRefresh(h.inspection([h.row()]))
      XCTAssertFalse(h.model.needsRefresh)
    }

    func testRevokeAcknowledgementNeedsAbsentExactIDAndDoesNotRemoveOtherShareMetadata() async {
      let h = Harness()
      h.refreshed = h.inspection([h.row(), h.row("other")])
      h.model.revoke("share", using: h.services())
      await settled(h.model)
      XCTAssertTrue(h.model.needsRefresh)
      h.model.observedRefresh(h.inspection([h.row("other")]))
      XCTAssertFalse(h.model.needsRefresh)
      XCTAssertEqual(h.revokes, 1)
      XCTAssertEqual(h.copies, 0)
      XCTAssertTrue(h.model.notice?.contains("Other shares") == true)
    }

    func testUncertainWriteRequiresRefreshAndNeverRetries() async {
      let h = Harness()
      h.createFailure = PublicLinkError.outcomeUncertain
      h.model.create(h.draft, using: h.services())
      await settled(h.model)
      XCTAssertEqual(h.creates, 1)
      XCTAssertEqual(h.refreshes, 0)
      XCTAssertTrue(h.model.needsRefresh)
      XCTAssertTrue(h.model.notice?.contains("may have changed") == true)
      h.model.create(h.draft, using: h.services())
      XCTAssertEqual(h.creates, 1)
    }

    func testLateRetrievedURLCannotReachClipboardAfterAccountChange() async {
      let h = Harness()
      let entered = expectation(description: "Retrieve started")
      var resume: CheckedContinuation<TransientPublicLink, Never>?
      var services = h.services()
      services = PublicLinkServices(
        current: services.current, create: services.create,
        retrieve: { _ in
          await withCheckedContinuation { continuation in
            resume = continuation
            entered.fulfill()
          }
        }, revoke: services.revoke, refresh: services.refresh, copy: services.copy)
      h.model.copy("share", using: services)
      let started = await XCTWaiter().fulfillment(of: [entered], timeout: 3)
      XCTAssertEqual(started, .completed)
      h.current = false
      h.model.invalidate()
      resume?.resume(returning: h.link)
      await settled(h.model)
      XCTAssertEqual(h.copies, 0)
      XCTAssertNil(h.model.notice)
    }

    func testExplicitCopyPublishesOnlyAfterFreshRetrieval() async {
      let h = Harness()
      h.model.copy("share", using: h.services())
      await settled(h.model)
      XCTAssertEqual(h.retrieves, 1)
      XCTAssertEqual(h.copies, 1)
      XCTAssertEqual(h.creates, 0)
      XCTAssertEqual(h.revokes, 0)
    }

    func testCancelRetainsBusyUntilNoncooperativeOperationFinishesAndNeedsRefresh() async {
      let h = Harness()
      let entered = expectation(description: "Create started")
      var resume: CheckedContinuation<PublicLinkAcknowledgement, Never>?
      let base = h.services()
      let services = PublicLinkServices(
        current: base.current,
        create: { _ in
          h.creates += 1
          return await withCheckedContinuation { continuation in
            resume = continuation
            entered.fulfill()
          }
        }, retrieve: base.retrieve, revoke: base.revoke, refresh: base.refresh, copy: base.copy)
      h.model.create(h.draft, using: services)
      let started = await XCTWaiter().fulfillment(of: [entered], timeout: 3)
      XCTAssertEqual(started, .completed)
      h.model.cancel()
      XCTAssertTrue(h.model.busy)
      h.model.create(h.draft, using: services)
      XCTAssertEqual(h.creates, 1)
      resume?.resume(returning: PublicLinkAcknowledgement(shareID: "share"))
      await settled(h.model)
      XCTAssertTrue(h.model.needsRefresh)
      XCTAssertEqual(h.refreshes, 0)
    }

    func testManagementGateRejectsUnknownOrOtherResourceMetadata() {
      let h = Harness()
      XCTAssertTrue(PublicLinksController.canManage(h.row(), item: h.item))
      for row in [
        h.row(association: .otherResource), h.row(association: .unspecified),
        h.row(permissions: .unsupportedBits(64)), h.row(permissions: .unspecified),
        h.row(permissions: .recognizedBits(4)), h.row(isFolder: nil), h.row(isFolder: true),
      ] {
        XCTAssertFalse(PublicLinksController.canManage(row, item: h.item))
      }
    }

    private func settled(_ model: PublicLinksController) async {
      let ready = expectation(description: "Operation settled")
      let observation = model.$busy.filter { !$0 }.prefix(1).sink { _ in ready.fulfill() }
      defer { observation.cancel() }
      let result = await XCTWaiter().fulfillment(of: [ready], timeout: 3)
      XCTAssertEqual(result, .completed)
    }

    @MainActor
    private final class Harness {
      let model = PublicLinksController()
      let item = UITestFiles.items[2]
      let draft = PublicLinkDraft(password: "synthetic-password")
      let link = TransientPublicLink(URL(string: "https://public.example.invalid/s/synthetic")!)
      var current = true
      var creates = 0
      var retrieves = 0
      var revokes = 0
      var refreshes = 0
      var copies = 0
      var createFailure: PublicLinkError?
      var refreshed: ItemSharingInspection?

      func services() -> PublicLinkServices {
        PublicLinkServices(
          current: { self.current },
          create: { _ in
            self.creates += 1
            if let failure = self.createFailure { throw failure }
            return PublicLinkAcknowledgement(shareID: "share")
          },
          retrieve: { _ in
            self.retrieves += 1
            return self.link
          },
          revoke: { id in
            self.revokes += 1
            return PublicLinkAcknowledgement(shareID: id)
          },
          refresh: {
            self.refreshes += 1
            return self.refreshed
          },
          copy: { _ in self.copies += 1 })
      }

      func row(
        _ id: String = "share", association: ItemShareAssociation = .inspectedResource,
        permissions: ItemSharePermissions = .recognizedBits(1), isFolder: Bool? = false
      ) -> ItemShareRow {
        ItemShareRow(
          id: id, kind: .publicLink, resourceID: item.id, association: association, path: nil,
          recipientID: nil, displayName: nil, additionalInfo: nil, permissions: permissions,
          label: nil, expiration: nil, isFolder: isFolder)
      }

      func inspection(_ rows: [ItemShareRow]) -> ItemSharingInspection {
        ItemSharingInspection(
          accountID: UITestFiles.account.id, server: UITestFiles.server,
          item: item, space: UITestFiles.space,
          capabilities: ItemSharingCapabilities(
            sharingEnabled: true, publicLinksEnabled: true, guestInvitationsEnabled: false,
            publicLinkPasswordSupported: true, publicLinkPasswordEnforced: false,
            publicLinkExpirationSupported: true, publicLinkExpirationEnforced: false,
            publicLinkExpirationDays: nil), rows: rows)
      }
    }
  }
#endif
