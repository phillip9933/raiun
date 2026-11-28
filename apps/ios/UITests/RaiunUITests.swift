import XCTest

/// Exercises native SwiftUI with explicit synthetic fixtures, never a server account.
final class RaiunUITests: XCTestCase {
    @MainActor
    func testNormalLaunchRequiresSignIn() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.textFields["login.server"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Files"].exists)
        capture(app, name: "light-sign-in-default")
    }

    @MainActor
    func testTabsAndSearchWithSyntheticFiles() throws {
        continueAfterFailure = false
        let app = launchFixture(theme: "light")
        XCTAssertTrue(app.staticTexts["Project plan.pdf"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Autumn in Kyoto.jpg"].exists)
        capture(app, name: "light-files-synthetic")
        try auditSynthetic(app)

        let search = app.textFields["files.search"]
        XCTAssertTrue(search.exists)
        search.tap()
        search.typeText("Project plan")
        XCTAssertTrue(app.staticTexts["Project plan.pdf"].exists)
        XCTAssertFalse(app.staticTexts["Autumn in Kyoto.jpg"].exists)
        capture(app, name: "light-search-synthetic")
        // Clear the filter before checking the separate tab destinations.
        app.buttons["Clear search"].tap()
        app.buttons["Offline"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["screen.offline"].waitForExistence(timeout: 5))
        capture(app, name: "light-offline-synthetic")
        app.buttons["Transfers"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["screen.transfers"].waitForExistence(timeout: 5))
        capture(app, name: "light-transfers-synthetic")
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["screen.settings"].waitForExistence(timeout: 5))
        capture(app, name: "light-settings-synthetic")
        try auditSynthetic(app)
    }

    @MainActor
    func testDarkThemeCaptures() {
        continueAfterFailure = false
        let app = launchFixture(theme: "dark")
        XCTAssertTrue(app.staticTexts["Project plan.pdf"].waitForExistence(timeout: 10))
        capture(app, name: "dark-files-synthetic")
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["screen.settings"].waitForExistence(timeout: 5))
        capture(app, name: "dark-settings-synthetic")
    }

    @MainActor
    func testAccessibilityTextRemainsNavigable() throws {
        continueAfterFailure = false
        let app = launchFixture(theme: "light")
        XCTAssertTrue(app.staticTexts["Project plan.pdf"].waitForExistence(timeout: 10))
        capture(app, name: "light-accessibility-text-files-synthetic")
        try auditSynthetic(app)
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["screen.settings"].waitForExistence(timeout: 5))
        capture(app, name: "light-accessibility-text-settings-synthetic")
    }

    @MainActor
    private func launchFixture(theme: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--ui-theme", theme]
        app.launch()
        let ready = app.buttons["Files"].waitForExistence(timeout: 10)
        capture(app, name: "\(theme)-fixture-launch-synthetic")
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "\(theme)-fixture-hierarchy-synthetic"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
        XCTAssertTrue(ready)
        XCTAssertTrue(app.buttons["Files"].isHittable)
        return app
    }

    @MainActor
    private func auditSynthetic(_ app: XCUIApplication) throws {
        // Detailed element output is restricted to the explicitly synthetic fixture process.
        XCTAssertTrue(app.launchArguments.contains("--ui-testing"))
        try app.performAccessibilityAudit(for: .all) { issue in
            let element = issue.element
            let details = """
                Synthetic UI accessibility audit
                Type: \(issue.auditType)
                Summary: \(issue.compactDescription)
                Details: \(issue.detailedDescription)
                Element identifier: \(element?.identifier ?? "none")
                Element label: \(element?.label ?? "none")
                Element frame: \(String(describing: element?.frame))
                """
            let attachment = XCTAttachment(string: details)
            attachment.name = "synthetic-accessibility-issue"
            attachment.lifetime = .keepAlways
            self.add(attachment)
            // False leaves every detected issue as a test failure.
            return false
        }
    }

    @MainActor
    private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
