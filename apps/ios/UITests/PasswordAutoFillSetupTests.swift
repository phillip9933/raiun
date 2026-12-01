#if DEBUG && RAIUN_AUTOFILL_ENVIRONMENT_COMPARISON
  import UIKit
  import XCTest

  /// DEV-LIMIT(IOS-012): Settings control on a new, workflow-owned Simulator only.
  final class PasswordAutoFillSetupTests: XCTestCase {
    @MainActor
    func testDisableAutoFillOnOwnedDisposableSimulator() throws {
      continueAfterFailure = false
      #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        let version = ProcessInfo.processInfo.operatingSystemVersion
        guard environment["IOS_PASSWORD_AUTOFILL_SETUP"] == "1",
          let expected = environment["IOS_PASSWORD_OWNED_SIMULATOR_UDID"],
          let actual = environment["SIMULATOR_UDID"],
          let owned = UUID(uuidString: expected), UUID(uuidString: actual) == owned,
          version.majorVersion == 18, version.minorVersion == 5
        else {
          XCTFail("Settings setup requires the explicit fresh owned iOS 18.5 Simulator.")
          throw SetupError.unavailable
        }
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        defer { settings.terminate() }
        try tapNamedText("General", in: settings)
        guard settings.navigationBars["General"].waitForExistence(timeout: 5) else {
          try stop(settings, stage: "general-unavailable")
        }
        try tapNamedText("AutoFill & Passwords", in: settings)
        guard settings.navigationBars["AutoFill & Passwords"].waitForExistence(timeout: 5) else {
          try stop(settings, stage: "autofill-page-unavailable")
        }
        let switches = settings.switches.matching(
          NSPredicate(format: "label == %@", "AutoFill Passwords and Passkeys"))
        let ready = XCTNSPredicateExpectation(
          predicate: NSPredicate { _, _ in switches.count == 1 }, object: nil)
        guard XCTWaiter.wait(for: [ready], timeout: 5) == .completed, switches.count == 1 else {
          try stop(settings, stage: "switch-not-unique")
        }
        let toggle = switches.element(boundBy: 0)
        guard toggle.identifier == "AutoFillToggle" else {
          try stop(settings, stage: "switch-identifier-unavailable")
        }
        let nativeSwitches = toggle.descendants(matching: .switch)
        guard nativeSwitches.count == 1 else {
          try stop(settings, stage: "switch-child-not-unique")
        }
        let nativeToggle = nativeSwitches.element(boundBy: 0)
        guard toggle.isHittable, toggle.isEnabled, nativeToggle.isHittable,
          nativeToggle.isEnabled, let before = toggle.value as? String,
          before == "0" || before == "1", (nativeToggle.value as? String) == before
        else { try stop(settings, stage: "switch-state-unavailable") }
        capture(settings, stage: "before", state: before)
        if before == "1" {
          guard switches.count == 1, toggle.identifier == "AutoFillToggle",
            nativeSwitches.count == 1, (toggle.value as? String) == "1",
            (nativeToggle.value as? String) == "1", toggle.isHittable, toggle.isEnabled,
            nativeToggle.isHittable, nativeToggle.isEnabled
          else { try stop(settings, stage: "switch-state-changed-before-tap") }
          // Settings exposes a row-sized Switch whose center is outside its native child.
          nativeToggle.tap()
        }
        let off = XCTNSPredicateExpectation(
          predicate: NSPredicate { _, _ in
            switches.count == 1 && toggle.identifier == "AutoFillToggle"
              && nativeSwitches.count == 1 && toggle.exists && nativeToggle.exists
              && (toggle.value as? String) == "0" && (nativeToggle.value as? String) == "0"
          }, object: nil)
        guard XCTWaiter.wait(for: [off], timeout: 5) == .completed else {
          try stop(settings, stage: "switch-off-not-verified")
        }
        capture(settings, stage: "after", state: "0")
      #else
        XCTFail("The Settings comparison cannot run on a physical device.")
        throw SetupError.unavailable
      #endif
    }

    private enum SetupError: Error { case unavailable }

    @MainActor
    private func tapNamedText(_ name: String, in settings: XCUIApplication) throws {
      let matches = settings.staticTexts.matching(NSPredicate(format: "label == %@", name))
      for attempt in 0...6 {
        guard matches.count <= 1 else { try stop(settings, stage: "navigation-not-unique") }
        if matches.count == 1 {
          let control = matches.element(boundBy: 0)
          if control.isHittable {
            control.tap()
            return
          }
        }
        guard attempt < 6 else { break }
        let frame = settings.frame
        let origin = settings.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(
          CGVector(dx: frame.midX, dy: frame.minY + frame.height * 0.7))
        let end = origin.withOffset(
          CGVector(dx: frame.midX, dy: frame.minY + frame.height * 0.3))
        start.press(
          forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
      }
      try stop(settings, stage: "named-navigation-unavailable")
    }

    @MainActor
    private func stop(_ settings: XCUIApplication, stage: String) throws -> Never {
      capture(settings, stage: stage, state: "unavailable")
      XCTFail("The exact native Settings control or state is unavailable; comparison stopped.")
      throw SetupError.unavailable
    }

    @MainActor
    private func capture(_ settings: XCUIApplication, stage: String, state: String) {
      let provenance = XCTAttachment(
        string: """
          Disposable Simulator AutoFill environment comparison; no product-fix acceptance.
          Exact named AutoFill Passwords and Passkeys switch; stage=\(stage); state=\(state).
          No account, password store, private URL or preference-key access.
          """)
      provenance.name = "autofill-settings-\(stage)-provenance"
      provenance.lifetime = .keepAlways
      add(provenance)
      let screenshot = XCTAttachment(screenshot: settings.screenshot())
      screenshot.name = "autofill-settings-\(stage)-native-synthetic"
      screenshot.lifetime = .keepAlways
      add(screenshot)
      let hierarchy = XCTAttachment(string: settings.debugDescription)
      hierarchy.name = "autofill-settings-\(stage)-hierarchy-synthetic"
      hierarchy.lifetime = .keepAlways
      add(hierarchy)
    }
  }
#endif
