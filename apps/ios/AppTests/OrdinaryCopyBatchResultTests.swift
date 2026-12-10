import RaiunCore
import XCTest

@testable import Raiun

final class OrdinaryCopyBatchResultTests: XCTestCase {
  func testCancellationAfterSubmissionLeavesOneUnconfirmed() {
    let stop = AppStore.ordinaryCopyBatchStop(CancellationError(), submitted: true)
    let result = OrdinaryCopyBatchResult(requested: 5, acknowledged: 2, stop: stop)
    XCTAssertEqual(result.uncertain, 1)
    XCTAssertEqual(result.rejected, 0)
    XCTAssertEqual(result.unattempted, 2)
  }

  func testOnlyVerifiedConditionalRefusalIsKnownAfterSubmission() {
    XCTAssertEqual(
      AppStore.ordinaryCopyBatchStop(CloudError.http(412), submitted: true), .unconfirmed)
    XCTAssertEqual(
      AppStore.ordinaryCopyBatchStop(ReviewedCopyError.refusedCondition, submitted: true), .rejected
    )
    XCTAssertEqual(
      AppStore.ordinaryCopyBatchStop(CancellationError(), submitted: false), .cancelled)
    XCTAssertEqual(
      AppStore.ordinaryCopyBatchStop(CloudError.preconditionRequired, submitted: false), .rejected)
  }
}
