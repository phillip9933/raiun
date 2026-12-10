import Foundation
import XCTest

@testable import RaiunCore

final class ProjectSpaceQuotaInputTests: XCTestCase {
  func testConvertsDecimalCommaAndExponentExactly() {
    XCTAssertEqual(ProjectSpaceQuotaInput.bytes(from: " 1,5 "), 1_610_612_736)
    XCTAssertEqual(ProjectSpaceQuotaInput.bytes(from: "1.25e1"), 13_421_772_800)
    XCTAssertEqual(ProjectSpaceQuotaInput.bytes(from: "0.000000000931322574615478515625"), 1)
    XCTAssertEqual(ProjectSpaceQuotaInput.bytes(from: "9.31322574615478515625e-10"), 1)
    XCTAssertEqual(ProjectSpaceQuotaInput.bytes(from: "1e0"), 1_073_741_824)
  }

  func testRejectsFractionalByteAndMalformedOrAmbiguousInput() {
    for input in [
      "0.1", "1,000.5", "1,2,3", "1e", "1e999", "1e-31", "-1", "0", ".", "1 2",
    ] {
      XCTAssertNil(ProjectSpaceQuotaInput.bytes(from: input), "unexpectedly accepted \(input)")
    }
    XCTAssertNil(ProjectSpaceQuotaInput.bytes(from: String(repeating: "9", count: 129)))
  }

  func testAcceptsExactInt64BoundaryAndRejectsOverflow() {
    XCTAssertEqual(
      ProjectSpaceQuotaInput.bytes(from: "8589934591.999999999068677425384521484375"), Int64.max)
    XCTAssertNil(ProjectSpaceQuotaInput.bytes(from: "8589934592"))
  }

  func testPrefillUsesExactFiniteDecimalExpansion() {
    XCTAssertEqual(ProjectSpaceQuotaInput.gibibytes(for: 1), "0.000000000931322574615478515625")
    XCTAssertEqual(ProjectSpaceQuotaInput.gibibytes(for: 1_610_612_736), "1.5")
    XCTAssertEqual(
      ProjectSpaceQuotaInput.gibibytes(for: Int64.max), "8589934591.999999999068677425384521484375")
    XCTAssertEqual(ProjectSpaceQuotaInput.gibibytes(for: 0), "0")
  }
}
