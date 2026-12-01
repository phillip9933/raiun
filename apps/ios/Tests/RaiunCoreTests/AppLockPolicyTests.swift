import Foundation
import XCTest

@testable import RaiunCore

final class AppLockPolicyTests: XCTestCase {
  func testDefaultOffAndEnabledColdLaunchHaveDifferentAdmission() throws {
    var disabled = AppLockPolicy()
    disabled.becameActive(at: 0)
    let permit = try XCTUnwrap(disabled.permit())
    disabled.becameInactive()
    XCTAssertTrue(disabled.accepts(permit))
    disabled.enteredBackground(at: 1)
    XCTAssertTrue(disabled.accepts(permit))
    disabled.becameActive(at: 2)
    XCTAssertTrue(disabled.accepts(permit))
    XCTAssertNil(disabled.beginAuthentication())

    var enabled = AppLockPolicy(enabled: true)
    XCTAssertFalse(enabled.canAccess)
    XCTAssertNil(enabled.permit())
    XCTAssertNil(enabled.beginAuthentication())
    enabled.becameActive(at: 0)
    XCTAssertNil(enabled.beginAuthentication())
    enabled.setProtectedDataAvailable(true)
    let attempt = try XCTUnwrap(enabled.beginAuthentication())
    XCTAssertTrue(enabled.finishAuthentication(attempt, succeeded: true))
    XCTAssertTrue(enabled.canAccess)
  }

  func testCancelledConcurrentAndStaleAuthenticationCannotIssueAnUnlock() throws {
    var policy = ready()
    let old = try XCTUnwrap(policy.beginAuthentication())
    XCTAssertNil(policy.beginAuthentication())
    policy.cancelAuthentication()
    let current = try XCTUnwrap(policy.beginAuthentication())
    XCTAssertFalse(policy.finishAuthentication(old, succeeded: true))
    XCTAssertTrue(policy.isAuthenticationPending)
    XCTAssertFalse(policy.finishAuthentication(current, succeeded: false))
    XCTAssertFalse(policy.canAccess)
    let interrupted = try XCTUnwrap(policy.beginAuthentication())
    policy.enteredBackground(at: 1)
    policy.becameActive(at: 2)
    XCTAssertFalse(policy.finishAuthentication(interrupted, succeeded: true))
    XCTAssertFalse(policy.canAccess)
    let locked = try XCTUnwrap(policy.beginAuthentication())
    policy.lock()
    XCTAssertFalse(policy.finishAuthentication(locked, succeeded: true))
    let protected = try XCTUnwrap(policy.beginAuthentication())
    policy.setProtectedDataAvailable(false)
    policy.setProtectedDataAvailable(true)
    XCTAssertFalse(policy.finishAuthentication(protected, succeeded: true))
  }

  func testExplicitLockAndProtectedDataLossPermanentlyRevokeOldPermits() throws {
    var policy = try unlocked(delay: .thirtyMinutes)
    let first = try XCTUnwrap(policy.permit())
    policy.lock()
    XCTAssertFalse(policy.accepts(first))
    let attempt = try XCTUnwrap(policy.beginAuthentication())
    XCTAssertTrue(policy.finishAuthentication(attempt, succeeded: true))
    XCTAssertFalse(policy.accepts(first))
    let second = try XCTUnwrap(policy.permit())
    policy.setProtectedDataAvailable(false)
    XCTAssertFalse(policy.accepts(second))
    XCTAssertNil(policy.beginAuthentication())
    policy.setProtectedDataAvailable(true)
    XCTAssertFalse(policy.canAccess)
    let fresh = try XCTUnwrap(policy.beginAuthentication())
    XCTAssertTrue(policy.finishAuthentication(fresh, succeeded: true))
    XCTAssertFalse(policy.accepts(second))
  }

  func testEachBackgroundDelayHasAnExactExpiryAndDoesNotExtendOnDuplicateEvents() throws {
    for delay in AppLockPolicy.BackgroundDelay.allCases {
      var policy = try unlocked(delay: delay)
      let old = try XCTUnwrap(policy.permit())
      policy.becameInactive()
      policy.enteredBackground(at: 10)
      XCTAssertFalse(policy.canAccess)
      XCTAssertFalse(policy.accepts(old))
      let seconds = Double(delay.rawValue) * 60
      if seconds > 0 {
        policy.enteredBackground(at: 11)
        policy.becameActive(at: 10 + seconds - 0.001)
        XCTAssertTrue(policy.canAccess)
        XCTAssertFalse(policy.accepts(old))
        XCTAssertNotNil(policy.permit())
      } else {
        policy.becameActive(at: 10)
        XCTAssertFalse(policy.canAccess)
      }
      var expired = try unlocked(delay: delay)
      expired.enteredBackground(at: 10)
      expired.enteredBackground(at: 10)
      expired.becameActive(at: 10 + seconds)
      XCTAssertFalse(expired.canAccess)
      XCTAssertNil(expired.permit())
    }
  }

  func testTemporaryInactivityPausesAccessAndKeepsTheCurrentPromptUntilActive() throws {
    var policy = ready()
    let attempt = try XCTUnwrap(policy.beginAuthentication())
    policy.becameInactive()
    XCTAssertTrue(policy.isAuthenticationPending)
    XCTAssertFalse(policy.canAccess)
    policy.becameActive(at: 1)
    XCTAssertTrue(policy.finishAuthentication(attempt, succeeded: true))
    let permit = try XCTUnwrap(policy.permit())
    policy.becameInactive()
    XCTAssertFalse(policy.accepts(permit))
    policy.becameActive(at: 2)
    XCTAssertTrue(policy.accepts(permit))

    policy.lock()
    let inactive = try XCTUnwrap(policy.beginAuthentication())
    policy.becameInactive()
    XCTAssertFalse(policy.finishAuthentication(inactive, succeeded: true))
    policy.becameActive(at: 3)
    XCTAssertFalse(policy.canAccess)
  }

  func testInvalidOrBackwardTimeRevokesGrantsAndDoesNotPermitPendingAuthentication() throws {
    for time in [Double.nan, .infinity, -.infinity, -1, 9] {
      var policy = try unlocked(delay: .oneMinute)
      policy.becameActive(at: 10)
      let permit = try XCTUnwrap(policy.permit())
      policy.enteredBackground(at: time)
      policy.becameActive(at: 11)
      XCTAssertFalse(policy.accepts(permit))
      XCTAssertFalse(policy.canAccess)
    }
    var pending = ready()
    let attempt = try XCTUnwrap(pending.beginAuthentication())
    pending.becameActive(at: .nan)
    XCTAssertFalse(pending.finishAuthentication(attempt, succeeded: true))
    var overflow = try unlocked(delay: .thirtyMinutes)
    overflow.enteredBackground(at: .greatestFiniteMagnitude)
    overflow.becameActive(at: .greatestFiniteMagnitude)
    XCTAssertFalse(overflow.canAccess)
  }

  func testReplacingPolicyCannotRestoreAnOldPermitEvenWhenDisabled() throws {
    let first = try unlocked(delay: .fiveMinutes)
    let permit = try XCTUnwrap(first.permit())
    let replacement = AppLockPolicy()
    XCTAssertTrue(replacement.canAccess)
    XCTAssertFalse(replacement.accepts(permit))
    let disabledPermit = try XCTUnwrap(replacement.permit())
    var cold = AppLockPolicy(enabled: true, backgroundDelay: .fiveMinutes)
    cold.setProtectedDataAvailable(true)
    cold.becameActive(at: 0)
    XCTAssertFalse(cold.accepts(permit))
    XCTAssertFalse(cold.accepts(disabledPermit))
    XCTAssertFalse(cold.canAccess)
    let attempt = try XCTUnwrap(cold.beginAuthentication())
    XCTAssertTrue(cold.finishAuthentication(attempt, succeeded: true))
    XCTAssertFalse(cold.accepts(disabledPermit))
  }

  private func ready(delay: AppLockPolicy.BackgroundDelay = .immediate) -> AppLockPolicy {
    var policy = AppLockPolicy(enabled: true, backgroundDelay: delay)
    policy.setProtectedDataAvailable(true)
    policy.becameActive(at: 0)
    return policy
  }

  private func unlocked(delay: AppLockPolicy.BackgroundDelay) throws -> AppLockPolicy {
    var policy = ready(delay: delay)
    let attempt = try XCTUnwrap(policy.beginAuthentication())
    XCTAssertTrue(policy.finishAuthentication(attempt, succeeded: true))
    return policy
  }
}
