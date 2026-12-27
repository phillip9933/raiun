import Foundation
import XCTest

@testable import Raiun

final class PublicFormDraftValueTests: XCTestCase {
  func testParsesCompleteLocalizedDecimal() throws {
    XCTAssertEqual(
      try PublicFormDraftValue.number("-1.25", locale: Locale(identifier: "en_US")), -1.25)
    XCTAssertEqual(
      try PublicFormDraftValue.number("-1,25", locale: Locale(identifier: "de_DE")), -1.25)
    XCTAssertEqual(try PublicFormDraftValue.number("0", locale: Locale(identifier: "en_US")), 0)
  }

  func testRejectsPrefixMatchesAndAmbiguousNumberSpelling() {
    let locale = Locale(identifier: "en_US")
    for spelling in ["1abc", "1.2.3", "NaN", "∞", "1,000", "0x1p1", ""] {
      XCTAssertThrowsError(try PublicFormDraftValue.number(spelling, locale: locale))
    }
    XCTAssertThrowsError(
      try PublicFormDraftValue.number("1.000", locale: Locale(identifier: "de_DE")))
  }
}
