import Foundation
import XCTest

@testable import Raiun

@MainActor
final class SyncRefreshSchedulingTests: XCTestCase {
  func testDueClaimAdvancesOnlyThatPairAndPreventsReplay() {
    let runs = FolderBackupRunCoordinator()
    let first = UUID()
    let second = UUID()
    let start = ContinuousClock.now
    let due = runs.automaticDeadline(for: first, now: start)
    XCTAssertEqual(runs.automaticDeadline(for: second, now: start), due)
    let firstWake = request(pairID: first, due: due)
    let secondWake = request(pairID: second, due: due)

    XCTAssertFalse(runs.claimBackgroundSync(firstWake, now: due - .milliseconds(1)))
    XCTAssertTrue(runs.claimBackgroundSync(firstWake, now: due))
    XCTAssertFalse(runs.claimBackgroundSync(firstWake, now: due))
    XCTAssertEqual(runs.automaticDeadline(for: first), due + .seconds(900))
    XCTAssertEqual(runs.automaticDeadline(for: second), due)
    XCTAssertTrue(runs.claimBackgroundSync(secondWake, now: due + .seconds(60)))
  }

  func testBusyWakePreservesDuePairWithoutStoppingOtherWork() async throws {
    let runs = FolderBackupRunCoordinator()
    let pair = UUID()
    let due = runs.automaticDeadline(for: pair)
    let wake = request(pairID: pair, due: due)
    let otherWork = try runs.start { FolderBackupSummary() }

    XCTAssertFalse(runs.claimBackgroundSync(wake, now: due))
    XCTAssertEqual(runs.automaticDeadline(for: pair), due)
    XCTAssertFalse(otherWork.isCancelled)
    _ = try await otherWork.value
    XCTAssertTrue(runs.claimBackgroundSync(wake, now: due))
  }

  func testSystemRequestDateKeepsFractionalDeadlineAndClampsOverdueDate() {
    let now = ContinuousClock.now
    let wallTime = Date(timeIntervalSince1970: 1_767_225_600)
    let wake = request(pairID: UUID(), due: now + .milliseconds(90_750))

    XCTAssertEqual(
      wake.backgroundDate(now: now, wallTime: wallTime), wallTime.addingTimeInterval(90.75))
    XCTAssertEqual(wake.backgroundDate(now: now + .seconds(91), wallTime: wallTime), wallTime)
  }

  private func request(pairID: UUID, due: ContinuousClock.Instant) -> SyncRefresh {
    var scenes = AppLockSceneState()
    let scene = scenes.register(.active)
    return SyncRefresh(
      accountGeneration: UUID(), lockEpoch: UUID(), schedule: UUID(), scene: scene,
      sceneEpoch: UUID(), pairID: pairID, consent: UUID(), due: due)
  }
}
