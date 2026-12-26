import Foundation
import RaiunCore
import XCTest

@testable import Raiun

@MainActor
final class BackupCheckScheduleTests: XCTestCase {
  func testOnlyDueWorkRunsAndOnlyOneSceneCanClaimIt() async throws {
    let schedule = BackupCheckSchedule()
    let first = UUID()
    let second = UUID()
    let start = ContinuousClock.now
    let wall = Date(timeIntervalSince1970: 1_767_225_600)
    let future = wall.addingTimeInterval(900)
    let saved = [first, second].map { BackupScheduleDeadline(consentID: $0, due: future) }
    let initial = try XCTUnwrap(schedule.next(saved, now: start, wallTime: wall))
    XCTAssertEqual(initial.deadline, start + .seconds(900))
    XCTAssertFalse(schedule.claim(initial, now: start + .seconds(899)))
    let due = start + .seconds(900)
    XCTAssertTrue(schedule.claim(initial, now: due))
    let secondDue = try XCTUnwrap(schedule.next([saved[1]], now: due, wallTime: future))
    XCTAssertFalse(schedule.claim(secondDue, now: due))
    let moved = BackupScheduleDeadline(consentID: first, due: future.addingTimeInterval(900))
    _ = schedule.next([moved, saved[1]], now: due, wallTime: future)
    schedule.finish(first, status: .review)
    XCTAssertEqual(schedule.statuses[first], .review)
    XCTAssertFalse(schedule.claim(initial, now: due))
    XCTAssertTrue(schedule.claim(secondDue, now: due))
    schedule.finish(second, status: nil)
    XCTAssertNil(schedule.statuses[second])
  }

  func testInterruptionDelayIsRecoveredAndACompletePassWaitsNormalInterval() async throws {
    let id = UUID()
    let start = ContinuousClock.now
    let wall = Date(timeIntervalSince1970: 1_767_225_600)
    let during = BackupScheduleDeadline(
      consentID: id, due: wall.addingTimeInterval(BackupScheduleDeadline.interruptionDelay))
    let launched = BackupCheckSchedule()
    let retry = try XCTUnwrap(launched.next([during], now: start, wallTime: wall))
    XCTAssertFalse(launched.claim(retry, now: start + .seconds(119)))
    XCTAssertTrue(launched.claim(retry, now: start + .seconds(120)))
    launched.markUploading(id)
    XCTAssertEqual(launched.runningUpload, id)
    launched.finish(id, status: .automaticStopped)
    XCTAssertNil(launched.runningUpload)
    let after = BackupScheduleDeadline(consentID: id, due: wall.addingTimeInterval(1_020))
    let relaunch = BackupCheckSchedule()
    let later = try XCTUnwrap(
      relaunch.next([after], now: start + .seconds(120), wallTime: wall.addingTimeInterval(120)))
    XCTAssertEqual(later.deadline, start + .seconds(1_020))
  }

  func testBackgroundRearmsFromThePersistedScheduleBeforeAnExpiredCheck() async throws {
    let schedule = BackupCheckSchedule()
    let first = BackupScheduleDeadline(consentID: UUID(), due: .distantPast)
    let second = BackupScheduleDeadline(consentID: UUID(), due: .distantPast)
    let due = try XCTUnwrap(schedule.next([first, second]))
    XCTAssertTrue(schedule.claim(due))
    var saved = [first, second]
    var requested: [UUID] = []
    let task = Task {
      await schedule.runClaimed(
        due.saved, current: { !Task.isCancelled },
        moveDeadline: { expected, deadline in
          XCTAssertEqual(expected, first)
          let moved = BackupScheduleDeadline(consentID: expected.consentID, due: deadline)
          saved[0] = moved
          return moved
        },
        rearmBackground: {
          XCTAssertGreaterThan(saved[0].due, Date.now)
          let next = try XCTUnwrap(schedule.next(saved))
          requested.append(next.saved.consentID)
        },
        check: {
          XCTAssertEqual(requested, [second.consentID])
          withUnsafeCurrentTask { $0?.cancel() }
          return .review
        })
    }
    let ran = await task.value
    XCTAssertTrue(ran)
    XCTAssertEqual(requested, [second.consentID])
    XCTAssertTrue(schedule.statuses.isEmpty)
    XCTAssertTrue(schedule.claim(try XCTUnwrap(schedule.next(saved))))
  }

  func testBackgroundDoesNotRearmOrReadTheSourceAfterConsentChanges() async throws {
    let schedule = BackupCheckSchedule()
    let due = try XCTUnwrap(
      schedule.next([BackupScheduleDeadline(consentID: UUID(), due: .distantPast)]))
    XCTAssertTrue(schedule.claim(due))
    var current = true
    let ran = await schedule.runClaimed(
      due.saved, current: { current },
      moveDeadline: { expected, deadline in
        current = false
        return BackupScheduleDeadline(consentID: expected.consentID, due: deadline)
      },
      rearmBackground: { XCTFail("Consent changed before the refresh was armed") },
      check: {
        XCTFail("Consent changed before the source check")
        return .review
      })
    XCTAssertFalse(ran)
    XCTAssertTrue(schedule.statuses.isEmpty)
  }

  func testFailedCompletionKeepsTheAlreadyArmedInterruptionDeadline() async throws {
    let schedule = BackupCheckSchedule()
    let due = try XCTUnwrap(
      schedule.next([BackupScheduleDeadline(consentID: UUID(), due: .distantPast)]))
    XCTAssertTrue(schedule.claim(due))
    var saved = due.saved
    var requested: [BackupScheduleDeadline] = []
    let ran = await schedule.runClaimed(
      due.saved, current: { true },
      moveDeadline: { expected, deadline in
        XCTAssertEqual(expected, saved)
        guard saved == due.saved else { throw CocoaError(.fileWriteNoPermission) }
        saved = BackupScheduleDeadline(consentID: expected.consentID, due: deadline)
        return saved
      }, rearmBackground: { requested.append(saved) }, check: { .review })
    XCTAssertFalse(ran)
    XCTAssertEqual(requested, [saved])
    XCTAssertEqual(schedule.statuses[due.saved.consentID], .checkFailed)
  }

  func testRetiredConsentDoesNotPublishLateStatusAndClockRollbackIsBounded() async throws {
    let schedule = BackupCheckSchedule()
    let retired = UUID()
    let current = UUID()
    let start = ContinuousClock.now
    let wall = Date(timeIntervalSince1970: 1_767_225_600)
    let record = BackupScheduleDeadline(consentID: retired, due: wall)
    let due = try XCTUnwrap(schedule.next([record], now: start, wallTime: wall))
    XCTAssertTrue(schedule.claim(due, now: start))
    XCTAssertNil(schedule.next([], now: start, wallTime: wall))
    schedule.finish(retired, status: .checkFailed)
    XCTAssertTrue(schedule.statuses.isEmpty)

    let far = BackupScheduleDeadline(consentID: current, due: wall.addingTimeInterval(20_000))
    let bounded = try XCTUnwrap(schedule.next([far], now: start, wallTime: wall))
    XCTAssertEqual(bounded.deadline, start + .seconds(900))
    XCTAssertEqual(bounded.backgroundDate, wall.addingTimeInterval(900))
    let jumped = try XCTUnwrap(
      schedule.next([far], now: start + .seconds(5), wallTime: wall.addingTimeInterval(30_000)))
    XCTAssertEqual(jumped.deadline, bounded.deadline)
    XCTAssertEqual(
      jumped.rearmedBackgroundDate(
        now: start + .seconds(5), wallTime: wall.addingTimeInterval(30_000)),
      wall.addingTimeInterval(30_895))

  }
}
