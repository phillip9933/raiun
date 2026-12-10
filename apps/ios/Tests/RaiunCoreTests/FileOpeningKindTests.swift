import XCTest

@testable import RaiunCore

final class FileOpeningKindTests: XCTestCase {
  func testClassifiesOnlySupportedOrdinaryFileExtensionsCaseInsensitively() {
    XCTAssertEqual(FileOpeningKind.classify(filename: "scan.PDF"), .pdf)
    XCTAssertEqual(FileOpeningKind.classify(filename: "Photo.HEIC"), .image)
    XCTAssertEqual(FileOpeningKind.classify(filename: "report.JSON"), .text)
    XCTAssertNil(FileOpeningKind.classify(filename: "archive.zip"))
    XCTAssertNil(FileOpeningKind.classify(filename: "README"))
  }
}
