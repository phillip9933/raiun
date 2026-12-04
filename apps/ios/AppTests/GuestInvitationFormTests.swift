#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class GuestInvitationFormTests: XCTestCase {
    private var roles: [GuestRole] {
      [GuestRole(id: GuestInvitationAppHarness.role, name: "Can view")]
    }
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    func testReviewPreservesExactChoiceAndOneShotConsumptionClearsPrivateFields() throws {
      let model = GuestInvitationFormModel()
      XCTAssertNil(model.draft(roles: roles, now: now))
      model.setEmail("New.Guest+Chosen@Example.TEST")
      model.setRole(roles[0].id)
      model.setUsesExpiry(true)
      model.setExpiry(now.addingTimeInterval(86_400))
      model.prepareReview(roles: roles, now: now)
      let review = try XCTUnwrap(model.review)
      XCTAssertEqual(review.draft.email, "New.Guest+Chosen@Example.TEST")
      XCTAssertEqual(review.draft.roleID, roles[0].id)
      XCTAssertEqual(review.role.name, roles[0].name)
      XCTAssertEqual(review.draft.expirationDateTime?.utf8.count, 20)
      XCTAssertTrue(review.draft.expirationDateTime?.hasSuffix("Z") == true)
      let draft = try XCTUnwrap(model.consume(review.id, roles: roles, now: now))
      XCTAssertEqual(draft.email, review.draft.email)
      XCTAssertNil(model.consume(review.id, roles: roles, now: now))
      XCTAssertEqual(model.email, "")
      XCTAssertEqual(model.roleID, "")
      XCTAssertFalse(model.usesExpiry)
      XCTAssertNil(model.review)
    }

    func testMalformedEmailUnadvertisedRoleAndPastExpiryCannotReachReview() {
      let model = GuestInvitationFormModel()
      model.setRole(roles[0].id)
      for email in ["", "name <guest@example.test>", "a\n@example.test"] {
        model.setEmail(email)
        model.prepareReview(roles: roles, now: now)
        XCTAssertNil(model.review)
      }
      model.setEmail("guest@example.test")
      model.setRole("2d00ce52-1fc2-4dbc-8b95-a73b73395f5a")
      model.prepareReview(roles: roles, now: now)
      XCTAssertNil(model.review)
      model.setRole(roles[0].id)
      model.setUsesExpiry(true)
      model.setExpiry(now.addingTimeInterval(-1))
      model.prepareReview(roles: roles, now: now)
      XCTAssertNil(model.review)
    }

    func testEditingOrClearingInvalidatesOldReviewBeforePublication() throws {
      let model = GuestInvitationFormModel()
      model.setEmail("guest@example.test")
      model.setRole(roles[0].id)
      model.prepareReview(roles: roles, now: now)
      let old = try XCTUnwrap(model.review)
      let effects = GuestInvitationAppEffects()
      let observer = model.objectWillChange.sink {
        effects.reenteredDraft = model.consume(old.id, roles: self.roles, now: self.now)
      }
      defer { observer.cancel() }
      model.setEmail("other@example.test")
      XCTAssertNil(effects.reenteredDraft)
      XCTAssertNil(model.review)
      model.clear()
      XCTAssertEqual(model.email, "")
      XCTAssertEqual(model.roleID, "")
      XCTAssertFalse(model.usesExpiry)
    }

    func testSynchronousObserverCannotConsumeSameReviewTwice() throws {
      let model = GuestInvitationFormModel()
      model.setEmail("guest@example.test")
      model.setRole(roles[0].id)
      model.prepareReview(roles: roles, now: now)
      let review = try XCTUnwrap(model.review)
      let effects = GuestInvitationAppEffects()
      let observer = model.objectWillChange.sink {
        effects.reenteredDraft = model.consume(review.id, roles: self.roles, now: self.now)
      }
      defer { observer.cancel() }
      XCTAssertNotNil(model.consume(review.id, roles: roles, now: now))
      XCTAssertNil(effects.reenteredDraft)
      XCTAssertNil(model.review)
      XCTAssertEqual(model.email, "")
    }
  }
#endif
