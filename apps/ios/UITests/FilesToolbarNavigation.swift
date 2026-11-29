import XCTest

/// Uses the explicit Files menu, never the platform's implicit toolbar overflow.
enum FilesToolbarNavigation {
  @MainActor
  static func openViewAndHistory(in app: XCUIApplication) throws {
    enum NavigationError: Error { case unavailable }
    let menu = app.buttons["files.view-history"]
    guard menu.waitForExistence(timeout: 5), menu.isHittable else {
      XCTFail("Files must expose its View and history menu directly.")
      throw NavigationError.unavailable
    }
    XCTAssertTrue(app.buttons["files.search-account"].isHittable)
    XCTAssertTrue(app.buttons["files.add"].exists)
    menu.tap()
  }
}
