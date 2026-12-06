import RaiunCore
import XCTest

final class AccountAccentTests: XCTestCase {
  func testAutomaticUsesAndroidPaletteOrderAndUTF16Hash() {
    XCTAssertEqual(
      AccountAccent.allCases, [.teal, .jade, .purple, .rose, .amber, .blue, .forest, .plum])
    XCTAssertEqual(AccountAccent.automatic(for: "account-1"), .jade)
    XCTAssertEqual(AccountAccent.automatic(for: "account-2"), .purple)
    XCTAssertEqual(AccountAccent.automatic(for: "A😀B"), .forest)
  }
}
