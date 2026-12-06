import Foundation
import XCTest

@testable import RaiunCore

final class UploadProgressTests: XCTestCase {
  func testProgressIsMonotonicBoundedThrottledAndFlushesActualFinalBytes() {
    let start = ContinuousClock.now
    var counter = UploadProgressCounter(total: 100)
    XCTAssertNil(counter.consume(-1, at: start))
    XCTAssertNil(counter.consume(101, at: start))
    XCTAssertEqual(counter.consume(1, at: start), FileUploadProgress(sent: 1, total: 100))
    XCTAssertNil(counter.consume(20, at: start + .milliseconds(100)))
    XCTAssertNil(counter.consume(10, at: start + .milliseconds(250)))
    XCTAssertNil(counter.consume(20, at: start + .milliseconds(250)))
    XCTAssertEqual(
      counter.consume(30, at: start + .milliseconds(250)),
      FileUploadProgress(sent: 30, total: 100))
    XCTAssertNil(counter.consume(99, at: start + .milliseconds(300)))
    XCTAssertEqual(
      counter.consume(100, at: start + .milliseconds(301)),
      FileUploadProgress(sent: 100, total: 100))
    XCTAssertNil(counter.consume(100, at: start + .seconds(1)))
    XCTAssertNil(counter.consume(99, at: start + .seconds(1)))
    XCTAssertNil(counter.consume(101, at: start + .seconds(1)))
  }

  func testEmptyBodyDoesNotManufactureAFullProgressEvent() {
    var counter = UploadProgressCounter(total: 0)
    XCTAssertNil(counter.consume(0, at: ContinuousClock.now))
    XCTAssertNil(counter.consume(1, at: ContinuousClock.now))
  }
}
