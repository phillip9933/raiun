import Foundation
import XCTest

@testable import Raiun

@MainActor
final class OrdinaryFileFavoriteBatchRunnerTests: XCTestCase {
  private enum Failure: Error { case uncertain, refresh }

  func testSequentialAcknowledgedActionsHaveOnlyOneFinalRefresh() async {
    var events: [String] = []
    let execution = await OrdinaryFileFavoriteBatchRunner.run(
      count: 3, requireCurrent: {},
      perform: { index in
        events.append("start-\(index)")
        await Task.yield()
        events.append("end-\(index)")
      }, refresh: { events.append("refresh") })
    XCTAssertEqual(events, ["start-0", "end-0", "start-1", "end-1", "start-2", "end-2", "refresh"])
    XCTAssertEqual(execution.result, .init(requested: 3, acknowledged: 3, status: .completed))
    XCTAssertNil(execution.failure)
  }

  func testUncertainActionStopsWithoutRetryOrCountingItsAttempt() async {
    var attempted: [Int] = []
    var refreshes = 0
    let execution = await OrdinaryFileFavoriteBatchRunner.run(
      count: 3, requireCurrent: {},
      perform: { index in
        attempted.append(index)
        if index == 1 { throw Failure.uncertain }
      }, refresh: { refreshes += 1 })
    XCTAssertEqual(attempted, [0, 1])
    XCTAssertEqual(refreshes, 0)
    XCTAssertEqual(execution.result, .init(requested: 3, acknowledged: 1, status: .stopped))
  }

  func testScopeLossAfterFirstAcknowledgementCannotStartTheNextFile() async {
    var current = true
    var attempted: [Int] = []
    let execution = await OrdinaryFileFavoriteBatchRunner.run(
      count: 3, requireCurrent: { if !current { throw CancellationError() } },
      perform: { index in
        attempted.append(index)
        current = false
      }, refresh: { XCTFail("A departed batch cannot refresh") })
    XCTAssertEqual(attempted, [0])
    XCTAssertEqual(execution.result, .init(requested: 3, acknowledged: 1, status: .cancelled))
  }

  func testRefreshFailurePreservesAcknowledgedCountWithoutReplayingActions() async {
    var attempted: [Int] = []
    let execution = await OrdinaryFileFavoriteBatchRunner.run(
      count: 2, requireCurrent: {}, perform: { attempted.append($0) },
      refresh: { throw Failure.refresh })
    XCTAssertEqual(attempted, [0, 1])
    XCTAssertEqual(execution.result, .init(requested: 2, acknowledged: 2, status: .refreshFailed))
  }

  func testCancellationAfterAnAcknowledgementStopsTheRemainingActions() async {
    let work = Task { @MainActor in
      await OrdinaryFileFavoriteBatchRunner.run(
        count: 3, requireCurrent: {}, perform: { _ in withUnsafeCurrentTask { $0?.cancel() } },
        refresh: { XCTFail("Cancelled batch cannot refresh") })
    }
    let execution = await work.value
    XCTAssertEqual(execution.result, .init(requested: 3, acknowledged: 1, status: .cancelled))
  }

  func testWithdrawnInitialScopeDoesNotAttemptAnyAction() async {
    let execution = await OrdinaryFileFavoriteBatchRunner.run(
      count: 2, requireCurrent: { throw CancellationError() },
      perform: { _ in XCTFail("No request is admitted") },
      refresh: { XCTFail("No refresh is admitted") })
    XCTAssertEqual(execution.result, .init(requested: 2, acknowledged: 0, status: .cancelled))
  }
}
