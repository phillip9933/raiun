import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class TransferDownloadRetryPolicyTests: XCTestCase {
  func testOnlyFailedOrInterruptedOrdinaryDownloadsOfferRetryIncludingLegacyDirection() {
    XCTAssertTrue(TransferDownloadRetryPolicy.eligible(entry(status: .failed)))
    XCTAssertTrue(TransferDownloadRetryPolicy.eligible(entry(status: .interrupted)))
    XCTAssertTrue(
      TransferDownloadRetryPolicy.eligible(entry(status: .failed, direction: .download)))
    for status in [
      TransferEntry.Status.cancelled, .completed, .alreadyPresent, .downloading, .uploading,
      .preparing,
    ] {
      XCTAssertFalse(TransferDownloadRetryPolicy.eligible(entry(status: status)))
    }
    XCTAssertFalse(TransferDownloadRetryPolicy.eligible(entry(status: .failed, direction: .upload)))
  }

  func testMissingStrongVersionUnknownSizeFoldersAndVaultsAreNotRetried() {
    for item in [
      file(etag: nil), file(etag: "W/\"v1\""), file(size: nil), file(size: -1),
      file(folder: true), file(encrypted: true),
    ] {
      XCTAssertFalse(TransferDownloadRetryPolicy.eligible(entry(status: .failed, item: item)))
    }
    var inconsistent = entry(status: .failed)
    inconsistent.uploadFailure = .occupiedDestination
    XCTAssertFalse(TransferDownloadRetryPolicy.eligible(inconsistent))
  }

  func testExactRetainedRowComparisonDoesNotUseLinguisticIdentityOrOnlyTheUUID() {
    let original = entry(status: .failed, item: file(id: "caf\u{e9}"))
    let alias = entry(status: .failed, item: file(id: "cafe\u{301}"))
    XCTAssertEqual(original.item.id, alias.item.id)
    XCTAssertFalse(TransferDownloadRetryPolicy.same(original, alias))
    var changed = original
    changed.received = 3
    XCTAssertFalse(TransferDownloadRetryPolicy.same(original, changed))
    changed = original
    changed.status = .cancelled
    XCTAssertFalse(TransferDownloadRetryPolicy.same(original, changed))
    XCTAssertTrue(TransferDownloadRetryPolicy.same(original, original))
  }

  func testNeedsAttentionGroupsFailuresAndInterruptionsWithoutHidingCancelledConflicts() {
    XCTAssertTrue(TransferDownloadRetryPolicy.needsAttention(entry(status: .failed)))
    XCTAssertTrue(TransferDownloadRetryPolicy.needsAttention(entry(status: .interrupted)))
    var conflict = entry(status: .failed, direction: .upload)
    conflict.uploadFailure = .occupiedDestination
    XCTAssertTrue(TransferDownloadRetryPolicy.needsAttention(conflict))
    conflict.status = .cancelled
    XCTAssertFalse(TransferDownloadRetryPolicy.needsAttention(conflict))
    XCTAssertTrue(conflict.canClearHistory)
    XCTAssertFalse(TransferDownloadRetryPolicy.needsAttention(entry(status: .completed)))
    XCTAssertFalse(TransferDownloadRetryPolicy.needsAttention(entry(status: .downloading)))
  }

  func testAlreadySavedGateRequiresExactIdentityVersionAndSize() {
    let source = entry(status: .failed)
    let exact = OfflineRecord(
      accountID: source.accountID, item: source.item, spaceID: source.space.id)
    XCTAssertTrue(TransferDownloadRetryPolicy.alreadySaved(source, records: [exact]))
    let wrong = [
      OfflineRecord(accountID: "other", item: source.item, spaceID: source.space.id),
      OfflineRecord(accountID: source.accountID, item: source.item, spaceID: "other"),
      OfflineRecord(accountID: source.accountID, item: file(id: "other"), spaceID: source.space.id),
      OfflineRecord(
        accountID: source.accountID, item: file(etag: "\"older\""), spaceID: source.space.id),
      OfflineRecord(accountID: source.accountID, item: file(size: 9), spaceID: source.space.id),
    ]
    for record in wrong {
      XCTAssertFalse(TransferDownloadRetryPolicy.alreadySaved(source, records: [record]))
    }
    let composed = entry(status: .failed, item: file(etag: "\"caf\u{e9}\""))
    let alias = OfflineRecord(
      accountID: source.accountID, item: file(etag: "\"cafe\u{301}\""), spaceID: source.space.id)
    XCTAssertEqual(composed.item.etag, alias.item.etag)
    XCTAssertFalse(TransferDownloadRetryPolicy.alreadySaved(composed, records: [alias]))
  }

  private func entry(
    status: TransferEntry.Status, direction: TransferEntry.Direction? = nil, item: CloudItem? = nil
  ) -> TransferEntry {
    TransferEntry(
      id: "retained", accountID: "account", item: item ?? file(),
      space: CloudSpace(
        id: "space", name: "Personal",
        davRoot: URL(string: "https://cloud.example.invalid/dav/spaces/space/")!, rootItemID: "root"
      ),
      startedAt: Date(timeIntervalSince1970: 1), status: status, received: 2, direction: direction)
  }

  private func file(
    id: String = "file", etag: String? = "\"v1\"", size: Int64? = 4,
    folder: Bool = false, encrypted: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: id, name: "same-name.txt",
      url: URL(string: "https://cloud.example.invalid/dav/spaces/space/file.txt")!,
      isFolder: folder,
      size: size, modifiedAt: nil, etag: etag, isEncryptedBoundary: encrypted)
  }
}
