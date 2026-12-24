import XCTest

@testable import RaiunCore

final class FolderSyncAutomaticPlanTests: XCTestCase {
  private typealias Row = FolderSyncPreview.Row
  private typealias Decision = FolderSyncDecision
  private let batchBytes: Int64 = 128 * 1_024 * 1_024

  private func local(size: Int64? = 1) -> Decision.Local {
    Decision.Local(sha256: String(repeating: "a", count: 64), size: size)!
  }

  private func remote(id: String = "remote", size: Int64? = 1) -> Decision.Remote {
    Decision.Remote(resourceID: id, etag: "\"revision\"", size: size)!
  }

  private func upload(_ name: String, size: Int64? = 1) -> Row {
    .init(name: name, value: .suggestUpload(source: local(size: size), destination: nil))
  }

  private func download(_ name: String, id: String = "remote", size: Int64? = 1) -> Row {
    .init(name: name, value: .suggestDownload(source: remote(id: id, size: size), preserving: nil))
  }

  func testDownloadConsentDoesNotAdmitUploadsOrUseTheirBudget() throws {
    let plan = try FolderSyncAutomaticPlan(
      rows: [upload("Huge.txt", size: .max), download("Small.txt")])
    XCTAssertEqual(plan.selected.map(\.name), ["Small.txt"])
    XCTAssertTrue(plan.needsReview)
    XCTAssertFalse(plan.hasMore)
  }

  @MainActor
  func testManualBatchAndSingleUseConsent() async throws {
    let id = UUID()
    let revision = UUID()
    let review = FolderSyncPreview(
      pairID: id, revision: revision,
      rows: [upload("Huge.txt", size: .max), download("Small.txt")])
    XCTAssertTrue(review.newFiles.isEmpty)
    try review.consumeAutomaticConsent(pairID: id, revision: revision)
    XCTAssertThrowsError(try review.consumeAutomaticConsent(pairID: id, revision: revision))
    let expired = FolderSyncPreview(pairID: id, revision: revision, rows: [])
    XCTAssertThrowsError(
      try expired.consumeAutomaticConsent(pairID: id, revision: revision, now: expired.expires))
    let allowed = FolderSyncPreview(
      pairID: id, revision: revision,
      rows: [
        upload("Upload.txt", size: batchBytes / 2), download("Download.txt", size: batchBytes / 2),
      ])
    XCTAssertEqual(allowed.newFiles.count, 2)
  }

  func testOnlySizedUnpairedDownloadsAreSelected() throws {
    let baseline = Decision.Baseline(local: local(), remote: remote())
    let rows = [
      upload("upload.txt", size: 0), download("download.txt"),
      upload("unknown-upload.txt", size: nil),
      download("unknown-download.txt", id: "unknown", size: nil),
      upload(".hidden.txt"), upload("archive.vault"), upload("Raiun server copy-old.txt"),
      Row(name: "folder", value: .missingInCloud),
      Row(name: "upload-edit.txt", value: .suggestUpload(source: local(), destination: remote())),
      Row(
        name: "download-edit.txt", value: .suggestDownload(source: remote(), preserving: local())),
      Row(name: "restore-device.txt", value: .offerDeviceRestore(baseline)),
      Row(name: "restore-cloud.txt", value: .offerCloudRestore(baseline)),
      Row(name: "conflict.txt", value: .conflict(.bothEdited)),
    ]
    let plan = try FolderSyncAutomaticPlan(rows: rows)
    XCTAssertEqual(plan.selected.map(\.name), ["download.txt"])
    XCTAssertTrue(plan.needsReview)
    XCTAssertFalse(plan.hasMore)
  }

  func testNewCloudNamesAlwaysRequireManualReview() throws {
    for size: Int64 in [0, 1, .max] {
      let plan = try FolderSyncAutomaticPlan(rows: [upload("new.txt", size: size)])
      XCTAssertTrue(plan.selected.isEmpty)
      XCTAssertTrue(plan.needsReview)
      XCTAssertFalse(plan.hasMore)
    }
  }

  func testCleanRowsLeaveNoWorkOrWarning() throws {
    let plan = try FolderSyncAutomaticPlan(rows: [
      .init(name: "current.txt", value: .unchanged), .init(name: "folder", value: .matchingFolder),
    ])
    XCTAssertTrue(plan.selected.isEmpty)
    XCTAssertFalse(plan.needsReview)
    XCTAssertFalse(plan.hasMore)
  }

  func testRejectsAmbiguousAndMalformedNamesAcrossAllRows() throws {
    for (candidate, other) in [
      ("same.txt", "same.txt"), ("Straße.txt", "STRASSE.txt"),
      ("café.txt", "cafe\u{301}.txt"), ("report.txt", ".report.txt.icloud"),
      ("safe.txt", "traversal%2Ffile"), ("safe.txt", "untrimmed.txt "),
    ] {
      XCTAssertThrowsError(
        try FolderSyncAutomaticPlan(rows: [
          self.upload(candidate), .init(name: other, value: .awaitingVerification),
        ]), other)
    }
  }

  func testRejectsTwoDownloadsOfTheSameResource() throws {
    XCTAssertThrowsError(try FolderSyncAutomaticPlan(rows: [download("one"), download("two")]))
  }

  func testSelectsAtMost32FilesAndDistinguishesMoreWorkFromReview() throws {
    let rows = (0..<33).map { download("file-\($0)", id: "id-\($0)") }
    let plan = try FolderSyncAutomaticPlan(rows: rows)
    XCTAssertEqual(plan.selected.map(\.name), rows.prefix(32).map(\.name))
    XCTAssertTrue(plan.hasMore)
    XCTAssertFalse(plan.needsReview)
  }

  func testReservesTheByteBudgetWithoutDiscardingLaterSmallerFiles() throws {
    let plan = try FolderSyncAutomaticPlan(rows: [
      download("first", id: "first", size: batchBytes - 1), download("would-exceed", size: 2),
      download("fits", id: "fits", size: 1), download("zero", id: "zero", size: 0),
    ])
    XCTAssertEqual(plan.selected.map(\.name), ["first", "fits", "zero"])
    XCTAssertTrue(plan.hasMore)
    XCTAssertFalse(plan.needsReview)
  }

  func testOversizedFileGetsAnEntireEmptyBatch() throws {
    let large = download("large", id: "large", size: Int64.max)
    let zero = download("zero", id: "zero", size: 0)
    for (first, second) in [(large, zero), (zero, large)] {
      let plan = try FolderSyncAutomaticPlan(rows: [first, second])
      XCTAssertEqual(plan.selected.map(\.name), [first.name])
      XCTAssertTrue(plan.hasMore)
      XCTAssertFalse(plan.needsReview)
    }
  }
}
