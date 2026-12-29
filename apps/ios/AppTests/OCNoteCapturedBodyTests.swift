import Foundation
import XCTest

@testable import Raiun

final class OCNoteCapturedBodyTests: XCTestCase {
  func testFailedObservationCannotReuseLastBodyForAnAutomaticCheckpoint() {
    let last = Data("last observed".utf8)
    var capture = OCNoteCapturedBody()
    capture.record(last)
    XCTAssertEqual(capture.current, last)

    capture.invalidate()
    XCTAssertNil(capture.current)
    XCTAssertEqual(capture.last, last, "Explicit retry may reopen the last observed bytes.")
  }

  func testAfterRetryOnlyTheNewlyValidatedBodyIsCurrent() {
    var capture = OCNoteCapturedBody()
    capture.record(Data("previous".utf8))
    capture.invalidate()
    let new = Data("new snapshot".utf8)

    capture.record(new)

    XCTAssertEqual(capture.current, new)
    XCTAssertEqual(capture.last, new)
  }
}
