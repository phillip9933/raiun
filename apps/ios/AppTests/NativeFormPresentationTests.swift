import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class NativeFormPresentationTests: XCTestCase {
  func testMatchesLabelsDescriptionsAndChoicesInOriginalOrder() throws {
    let form = try FormPreview.read(
      Data(
        #"""
        {"schemaVersion":1,"title":"Survey","description":"Review this sample.","fields":[
        {"id":"a","type":"text","label":"Café menu","description":"","required":false},
        {"id":"b","type":"textarea","label":"Invoice notes","description":"Rate at cafe\u0301","required":true},
        {"id":"c","type":"select","label":"Destination","description":"","required":true,
        "options":[{"id":"jp","label":"日本語の窓口"}]}]}
        """#.utf8))
    XCTAssertEqual(
      NativeFormPresentation.visibleIndices(in: form, query: " \n ", requiredOnly: false),
      [0, 1, 2])
    XCTAssertEqual(
      NativeFormPresentation.visibleIndices(in: form, query: " CAFÉ ", requiredOnly: false), [0, 1])
    XCTAssertEqual(
      NativeFormPresentation.visibleIndices(in: form, query: "CAFÉ", requiredOnly: true), [1])
    XCTAssertEqual(
      NativeFormPresentation.visibleIndices(in: form, query: "日本語", requiredOnly: true), [2])
    XCTAssertTrue(
      NativeFormPresentation.visibleIndices(in: form, query: "No match", requiredOnly: false)
        .isEmpty)
  }

  func testLimitsLongQueryWithoutSplittingASupplementaryScalar() {
    let text = String(repeating: "a", count: 255) + "😀b"
    let limited = NativeFormPresentation.searchInput(text)
    XCTAssertEqual(limited.unicodeScalars.count, 256)
    XCTAssertTrue(limited.hasSuffix("😀"))
  }

  func testMapsAllSupportedAnswerTypesToLocalizedKeys() {
    let expected = [
      "text": "Short text", "textarea": "Long text", "number": "Number",
      "email": "Email address", "url": "Web address", "radio": "Single choice",
      "checkbox": "Multiple selections", "select": "Dropdown", "boolean": "Yes or no",
      "date": "Date", "time": "Time", "file": "File upload",
    ]
    for (type, label) in expected {
      XCTAssertEqual(NativeFormPresentation.answerTypeLabel(type), label)
    }
    XCTAssertNil(NativeFormPresentation.answerTypeLabel("unsupported"))
  }
}
