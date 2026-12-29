import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class FolderBackupHealthTests: XCTestCase {
  func testSyncBackWaitsForOwnedWorkButCanLeaveNestedReviewDuringOtherRuns() {
    for isRoot in [true, false] {
      XCTAssertEqual(
        SyncReviewBackAction(hasActiveTask: true, isRoot: isRoot, canCompare: false), .waitForTask)
    }
    XCTAssertEqual(
      SyncReviewBackAction(hasActiveTask: false, isRoot: false, canCompare: false),
      .parent(compare: false))
    XCTAssertEqual(
      SyncReviewBackAction(hasActiveTask: false, isRoot: false, canCompare: true),
      .parent(compare: true))
    XCTAssertEqual(
      SyncReviewBackAction(hasActiveTask: false, isRoot: true, canCompare: false), .close)
  }

  func testInterruptedSelectionDistinguishesPreflightFromUnconfirmedChange() {
    var progress = SyncReviewProgress(total: 5)
    XCTAssertEqual(progress.untouched, 5)
    XCTAssertFalse(progress.unconfirmed)
    for index in 1...2 {
      progress.started()
      progress.confirmed(index)
    }
    XCTAssertEqual(progress.untouched, 3)
    XCTAssertFalse(progress.unconfirmed)
    progress.started()
    XCTAssertEqual(progress.verified, 2)
    XCTAssertTrue(progress.unconfirmed)
    XCTAssertEqual(progress.untouched, 2)
  }

  func testSyncReviewShowsEligibleActionsBeforeManualChecksAndCurrentFiles() throws {
    let local = try XCTUnwrap(FolderSyncDecision.Local(sha256: String(repeating: "a", count: 64)))
    let edited = try XCTUnwrap(FolderSyncDecision.Local(sha256: String(repeating: "b", count: 64)))
    let remote = try XCTUnwrap(FolderSyncDecision.Remote(resourceID: "fixture", etag: "\"1\""))
    let baseline = FolderSyncDecision.Baseline(local: local, remote: remote)
    let rows: [FolderSyncPreview.Row] = [
      .init(name: "Album", value: .matchingFolder),
      .init(name: "a-current.txt", value: .unchanged),
      .init(name: "b-conflict.txt", value: .conflict(.bothEdited)),
      .init(name: "c-upload.txt", value: .suggestUpload(source: local, destination: nil)),
      .init(name: "d-restore.txt", value: .offerCloudRestore(baseline)),
      .init(name: "e-replace.txt", value: .suggestUpload(source: local, destination: remote)),
      .init(name: "f-current.txt", value: .unchanged),
      .init(name: "g-saved-copy.txt", value: .serverCopySaved),
      .init(name: "h-download.txt", value: .suggestDownload(source: remote, preserving: nil)),
      .init(name: "i-edit.txt", value: .offerLocalEdit(local: edited, previous: baseline)),
    ]

    let review = FolderSyncReviewResults(rows: rows)
    XCTAssertEqual(review.folders.map(\.name), ["Album"])

    XCTAssertEqual(
      review.actionable.map(\.name),
      ["c-upload.txt", "d-restore.txt", "h-download.txt", "i-edit.txt"])
    XCTAssertEqual(
      review.manualChecks.map(\.name), ["b-conflict.txt", "e-replace.txt", "g-saved-copy.txt"])
    XCTAssertEqual(review.upToDate.map(\.name), ["a-current.txt", "f-current.txt"])
    XCTAssertEqual(
      review.orderedRows.map(\.name),
      [
        "c-upload.txt", "d-restore.txt", "h-download.txt", "i-edit.txt", "b-conflict.txt",
        "e-replace.txt", "g-saved-copy.txt", "a-current.txt", "f-current.txt",
      ])
  }

  func testOnlyTheOwnedActiveUploadCanShowProgress() {
    var health = FolderBackupHealth(profileID: UUID(), accountID: "account", reviewedCount: 2)
    let progress = FileUploadProgress(sent: 25, total: 100)
    XCTAssertEqual(health.phase(entry: entry(), progress: progress), .working)
    health.beginFile(transferID: "transfer")

    XCTAssertEqual(health.phase(entry: entry(), progress: progress), .sending(progress))
    XCTAssertEqual(
      health.phase(entry: entry(id: "other"), progress: progress), .working)
    XCTAssertEqual(
      health.phase(entry: entry(accountID: "other"), progress: progress), .working)
    XCTAssertEqual(
      health.phase(entry: entry(direction: .download), progress: progress), .working)
    XCTAssertEqual(
      health.phase(entry: entry(status: .failed), progress: progress), .working)
    XCTAssertTrue(health.matches(profileID: health.profileID, accountID: "account"))
    XCTAssertFalse(health.matches(profileID: UUID(), accountID: "account"))
    XCTAssertFalse(health.matches(profileID: health.profileID, accountID: "other"))
  }

  func testByteTotalsMustBeKnownAndSendingAllBytesAwaitsConfirmation() {
    var health = FolderBackupHealth(profileID: UUID(), accountID: "account", reviewedCount: 1)
    health.beginFile(transferID: "transfer")
    XCTAssertEqual(
      health.phase(entry: entry(status: .preparing), progress: nil), .preparing)
    XCTAssertEqual(health.phase(entry: entry(), progress: nil), .uploading)
    XCTAssertEqual(
      health.phase(entry: entry(total: 0), progress: FileUploadProgress(sent: 0, total: 0)),
      .uploading)
    XCTAssertEqual(
      health.phase(entry: entry(total: nil), progress: FileUploadProgress(sent: 50, total: 100)),
      .uploading)
    XCTAssertEqual(
      health.phase(entry: entry(), progress: FileUploadProgress(sent: 25, total: 101)),
      .uploading)
    XCTAssertEqual(
      health.phase(entry: entry(), progress: FileUploadProgress(sent: 101, total: 100)),
      .uploading)
    XCTAssertEqual(
      health.phase(entry: entry(), progress: FileUploadProgress(sent: 100, total: 100)),
      .confirming)
  }

  @MainActor
  func testCompletedRunClearsStatusBeforeAnUnscopedRunStarts() async throws {
    let coordinator = FolderBackupRunCoordinator()
    let health = FolderBackupHealth(profileID: UUID(), accountID: "account", reviewedCount: 2)
    let run = try coordinator.start(folderHealth: health) {
      coordinator.beginFolderFile(transferID: "first")
      XCTAssertEqual(coordinator.folderHealth?.transferID, "first")
      coordinator.finishFolderFile(transferID: "other")
      XCTAssertEqual(coordinator.folderHealth?.processedCount, 0)
      coordinator.finishFolderFile(transferID: "first")
      coordinator.finishFolderFile(transferID: "first")
      XCTAssertEqual(coordinator.folderHealth?.processedCount, 1)
      XCTAssertNil(coordinator.folderHealth?.transferID)
      coordinator.beginFolderFile(transferID: "second")
      coordinator.finishFolderFile(transferID: "second")
      XCTAssertEqual(coordinator.folderHealth?.processedCount, 2)
      return FolderBackupSummary(uploaded: 1, alreadyPresent: 1)
    }

    XCTAssertTrue(coordinator.running)
    XCTAssertEqual(coordinator.folderHealth, health)
    XCTAssertThrowsError(try coordinator.start { FolderBackupSummary() })
    let report = try await run.value
    XCTAssertEqual(report.uploaded, 1)
    XCTAssertEqual(report.alreadyPresent, 1)
    XCTAssertFalse(coordinator.running)
    XCTAssertNil(coordinator.folderHealth)

    let otherRun = try coordinator.start {
      XCTAssertNil(coordinator.folderHealth)
      return FolderBackupSummary()
    }
    XCTAssertNil(coordinator.folderHealth)
    _ = try await otherRun.value
  }

  @MainActor
  func testSyncRevocationOnlyStopsTheOwningSceneAndLeavesBackupsAlone() async throws {
    var scenes = AppLockSceneState()
    let owner = scenes.register(.active)
    let other = scenes.register(.active)
    let coordinator = FolderBackupRunCoordinator()
    let admission = ScanBatchAdmission()
    let revoke: @Sendable () -> Void = { admission.revoke() }
    let sync = try coordinator.start(revoke: revoke, syncScene: owner) {
      XCTFail("The scene retired before the copy could start.")
      return FolderBackupSummary()
    }
    coordinator.stopSync(in: other)
    XCTAssertFalse(sync.isCancelled)
    coordinator.stopSync(in: owner)
    XCTAssertTrue(sync.isCancelled)
    do {
      _ = try await sync.value
      XCTFail("Expected the sync to stop")
    } catch is CancellationError {}
    XCTAssertThrowsError(try admission.require())
    XCTAssertFalse(coordinator.running)

    let backup = try coordinator.start { FolderBackupSummary() }
    coordinator.stopSync(in: owner)
    XCTAssertFalse(backup.isCancelled)
    _ = try await backup.value
  }

  @MainActor
  func testAutomaticClockSurvivesSceneReturnAndConsentResetStartsANewInterval() async throws {
    let coordinator = FolderBackupRunCoordinator()
    let id = UUID()
    let now = ContinuousClock.now
    let deadline = now.advanced(by: .seconds(900))
    XCTAssertEqual(coordinator.automaticDeadline(for: id, now: now), deadline)
    XCTAssertEqual(coordinator.automaticDeadline(for: id, now: deadline), deadline)
    coordinator.deferAutomaticRun(for: id, now: deadline)
    XCTAssertEqual(coordinator.automaticDeadline(for: id), deadline.advanced(by: .seconds(900)))
    coordinator.automaticResult(for: id, needsReview: true, complete: false)
    coordinator.automaticResult(for: id, needsReview: false, complete: false)
    XCTAssertTrue(coordinator.automaticReviewNeeded.contains(id))
    coordinator.automaticResult(for: id, needsReview: false, complete: true)
    XCTAssertFalse(coordinator.automaticReviewNeeded.contains(id))
    coordinator.resetAutomaticSchedule(for: id)
    XCTAssertEqual(coordinator.automaticDeadline(for: id, now: now), deadline)
  }

  @MainActor
  func testReturningToForegroundStopsOnlyTheBackgroundSyncPass() async throws {
    var scenes = AppLockSceneState()
    let owner = scenes.register(.active)
    let coordinator = FolderBackupRunCoordinator()
    let id = UUID()
    let foreground = try coordinator.start(syncScene: owner, automaticPairID: id) {
      FolderBackupSummary()
    }
    coordinator.stopBackgroundSync()
    XCTAssertFalse(foreground.isCancelled)
    _ = try await foreground.value
    let ordinaryBackup = try coordinator.start { FolderBackupSummary() }
    coordinator.stopBackgroundSync()
    XCTAssertFalse(ordinaryBackup.isCancelled)
    _ = try await ordinaryBackup.value
    let background = try coordinator.start(automaticPairID: id) { FolderBackupSummary() }
    coordinator.stopSync(in: owner)
    XCTAssertFalse(background.isCancelled)
    coordinator.stopBackgroundSync()
    XCTAssertTrue(background.isCancelled)
    do {
      _ = try await background.value
      XCTFail("A cancelled background check completed")
    } catch is CancellationError {}
    XCTAssertFalse(coordinator.running)
    XCTAssertNil(coordinator.automaticPairID)
  }

  @MainActor
  func testLeavingSceneRevokesActiveAutomaticTransfer() async throws {
    var scenes = AppLockSceneState()
    let owner = scenes.register(.active)
    let coordinator = FolderBackupRunCoordinator()
    let admission = ScanBatchAdmission()
    let id = UUID()
    let (started, signal) = AsyncStream<Void>.makeStream()
    let revoke: @Sendable () -> Void = { admission.revoke() }
    let run = try coordinator.start(revoke: revoke, syncScene: owner, automaticPairID: id) {
      signal.yield()
      signal.finish()
      try await Task.sleep(for: .seconds(60))
      return FolderBackupSummary()
    }
    for await _ in started {
      XCTAssertEqual(coordinator.automaticPairID, id)
      coordinator.stopSync(in: owner)
      XCTAssertThrowsError(try admission.require())
    }
    do {
      _ = try await run.value
      XCTFail("An inactive scene kept copying")
    } catch is CancellationError {}
    XCTAssertNil(coordinator.automaticPairID)
    XCTAssertFalse(coordinator.running)
  }

  @MainActor
  func testCancellingAnActiveRunClearsItsTransientStatus() async throws {
    let coordinator = FolderBackupRunCoordinator()
    let health = FolderBackupHealth(profileID: UUID(), accountID: "account", reviewedCount: 1)
    let (started, signal) = AsyncStream<Void>.makeStream()
    let run = try coordinator.start(folderHealth: health) {
      coordinator.beginFolderFile(transferID: "active")
      signal.yield()
      signal.finish()
      try await Task.sleep(for: .seconds(60))
      return FolderBackupSummary()
    }
    for await _ in started {
      XCTAssertEqual(coordinator.folderHealth?.transferID, "active")
      coordinator.cancel()
    }
    do {
      _ = try await run.value
      XCTFail("Expected cancellation")
    } catch is CancellationError {}
    XCTAssertFalse(coordinator.running)
    XCTAssertNil(coordinator.folderHealth)
  }

  private func entry(
    id: String = "transfer", accountID: String = "account",
    status: TransferEntry.Status = .uploading,
    direction: TransferEntry.Direction = .upload, total: Int64? = 100
  ) -> TransferEntry {
    let root = URL(string: "https://backup.example.invalid/folder/")!
    return TransferEntry(
      id: id, accountID: accountID,
      item: CloudItem(
        id: "item", name: "Fixture.txt", url: root.appendingPathComponent("Fixture.txt"),
        isFolder: false, size: 100, modifiedAt: nil, etag: nil),
      space: CloudSpace(id: "personal", name: "Personal", davRoot: root, rootItemID: "root"),
      startedAt: Date(timeIntervalSince1970: 0), status: status, received: 0, direction: direction,
      totalBytes: total)
  }
}
