import Foundation
import XCTest

@testable import Raiun

@MainActor
final class BackupRunControlTests: XCTestCase {
  private final class Power: DownloadPowerSource {
    var connected = false
    var onLoss: (@MainActor @Sendable () -> Void)?
    func begin(onLoss: @escaping @MainActor @Sendable () -> Void) { self.onLoss = onLoss }
    func end() { onLoss = nil }
  }

  func testPowerRestrictionDefersWorkAndStopsOnDisconnect() async throws {
    let runs = FolderBackupRunCoordinator()
    let pair = UUID()
    let power = Power()
    let deferred = try runs.start(automaticPairID: pair, power: power) {
      XCTFail("Inspected a folder while power was unavailable")
      return FolderBackupSummary()
    }
    _ = try await deferred.value
    XCTAssertTrue(runs.waitingForPower.contains(pair))
    XCTAssertNil(power.onLoss)

    for notify in [true, false] {
      power.connected = true
      let admission = ScanBatchAdmission()
      let work = try runs.start(
        revoke: { admission.revoke() }, automaticPairID: pair, power: power,
        {
          XCTAssertFalse(runs.waitingForPower.contains(pair))
          power.connected = false
          if notify { power.onLoss?() }
          try runs.requireAutomaticPower(for: pair)
          XCTFail("Continued after power loss")
          return FolderBackupSummary()
        })
      do {
        _ = try await work.value
        XCTFail("Reported completion after power loss")
      } catch is CancellationError {}
      XCTAssertThrowsError(try admission.require())
      XCTAssertNil(power.onLoss)
      XCTAssertTrue(runs.waitingForPower.contains(pair))
    }
    let manual = try runs.start { FolderBackupSummary(uploaded: 1) }
    let completed = try await manual.value
    XCTAssertEqual(completed.uploaded, 1)
    runs.resetAutomaticSchedule(for: pair)
    XCTAssertFalse(runs.waitingForPower.contains(pair))
  }

  func testCancelAllStopsOnlyTheAffectedReviewAndNeverAcceptsAStalePrompt() async throws {
    let prompts = BackupConflictDecision()
    let other = BackupConflictDecision()
    let unaffected = Task { try await other.askToSkip("other.jpg") }
    let run = Task {
      var result = FolderBackupSummary()
      for outcome in [BackupFileCheck.Outcome.conflict, .conflict, .upload] {
        if try await result.shouldUpload(outcome, name: "photo.jpg", conflicts: prompts) {
          XCTFail("Scheduled a later upload after Cancel all")
        }
      }
    }
    let first = try await waitForPrompt(prompts)
    prompts.resolve(first, skip: true)
    let second = try await waitForPrompt(prompts)
    XCTAssertNotEqual(first, second)
    prompts.resolve(first, skip: true)
    XCTAssertEqual(prompts.request?.id, second)
    prompts.resolve(second, skip: false)
    do {
      try await run.value
      XCTFail("Cancelled backup completed")
    } catch is CancellationError {}
    XCTAssertNil(prompts.request)
    let independent = try await waitForPrompt(other)
    other.resolve(independent, skip: true)
    try await unaffected.value
  }

  func testCancellationWhileAwaitingConflictReleasesTheReview() async throws {
    let prompts = BackupConflictDecision()
    let run = Task { try await prompts.askToSkip("photo.jpg") }
    _ = try await waitForPrompt(prompts)
    run.cancel()
    do {
      try await run.value
      XCTFail("Ignored cancellation")
    } catch is CancellationError {}
    XCTAssertNil(prompts.request)
  }

  func testOccupiedAndIdenticalRemainDistinctWithoutAnUploadOrPrompt() async throws {
    let prompts = BackupConflictDecision()
    var result = FolderBackupSummary()
    for outcome in [BackupFileCheck.Outcome.occupied, .identical] {
      let upload = try await result.shouldUpload(outcome, name: "file", conflicts: prompts)
      XCTAssertFalse(upload)
    }
    XCTAssertNil(prompts.request)
    XCTAssertEqual(result.uploaded, 0)
    XCTAssertEqual(result.identical, 1)
    XCTAssertEqual(result.alreadyPresent, 1)
  }

  private func waitForPrompt(_ prompts: BackupConflictDecision) async throws -> UUID {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while prompts.request == nil && ContinuousClock.now < deadline { await Task.yield() }
    return try XCTUnwrap(prompts.request?.id)
  }
}
