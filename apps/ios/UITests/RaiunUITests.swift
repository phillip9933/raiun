import XCTest

/// Exercises native SwiftUI with explicit synthetic fixtures, never a server account.
final class RaiunUITests: XCTestCase {
    @MainActor
    func testNormalLaunchRequiresSignIn() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.textFields["login.server"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.tabBars.buttons["Files"].exists)
        capture(app, name: "light-sign-in-default")
    }

    @MainActor
    func testTabsAndSearchWithSyntheticFiles() throws {
        continueAfterFailure = false
        let app = launchFixture(theme: "light")
        XCTAssertTrue(app.staticTexts["Project plan.pdf"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Autumn in Kyoto.jpg"].exists)
        capture(app, name: "light-files-synthetic")
        try app.performAccessibilityAudit()

        let search = app.textFields["files.search"]
        XCTAssertTrue(search.exists)
        search.tap()
        search.typeText("Project plan")
        XCTAssertTrue(app.staticTexts["Project plan.pdf"].exists)
        XCTAssertFalse(app.staticTexts["Autumn in Kyoto.jpg"].exists)
        capture(app, name: "light-search-synthetic")
        // Clear the filter before checking the separate tab destinations.
        app.buttons["Clear search"].tap()
        app.tabBars.buttons["Offline"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["screen.offline"].waitForExistence(timeout: 5))
        capture(app, name: "light-offline-synthetic")
        app.tabBars.buttons["Transfers"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["screen.transfers"].waitForExistence(timeout: 5))
        capture(app, name: "light-transfers-synthetic")
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["screen.settings"].waitForExistence(timeout: 5))
        capture(app, name: "light-settings-synthetic")
        try app.performAccessibilityAudit()
    }

    @MainActor
    func testDarkThemeCaptures() {
        continueAfterFailure = false
        let app = launchFixture(theme: "dark")
        XCTAssertTrue(app.staticTexts["Project plan.pdf"].waitForExistence(timeout: 10))
        capture(app, name: "dark-files-synthetic")
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["screen.settings"].waitForExistence(timeout: 5))
        capture(app, name: "dark-settings-synthetic")
    }

    @MainActor
    func testAccessibilityTextRemainsNavigable() throws {
        continueAfterFailure = false
        let app = launchFixture(theme: "light", largeText: true)
        XCTAssertTrue(app.staticTexts["Project plan.pdf"].waitForExistence(timeout: 10))
        capture(app, name: "light-accessibility-text-files-synthetic")
        try app.performAccessibilityAudit()
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["screen.settings"].waitForExistence(timeout: 5))
        capture(app, name: "light-accessibility-text-settings-synthetic")
    }

    @MainActor
    private func launchFixture(theme: String, largeText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--ui-theme", theme]
        if largeText { app.launchArguments.append("--ui-large-text") }
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Files"].waitForExistence(timeout: 10))
        return app
    }

    @MainActor
    private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
