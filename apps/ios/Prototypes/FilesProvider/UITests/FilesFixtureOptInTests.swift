import Foundation
import XCTest
import notify

final class FilesFixtureOptInTests: XCTestCase {
  @MainActor
  func testEnableFixtureLocation() throws {
    try runFixtureLocation(observationOnly: false)
  }

  @MainActor
  func testObserveFilesAfterEdit() throws {
    try runFixtureLocation(observationOnly: true)
  }

  @MainActor
  private func runFixtureLocation(observationOnly: Bool) throws {
    continueAfterFailure = false
    executionTimeAllowance = observationOnly ? 600 : 360

    let fixture = XCUIApplication()
    fixture.launchArguments = [
      "--raiun-files-fixture-ui-enable", "83efc813-88af-412c-be90-798e0bcb8109",
    ]
    fixture.launch()
    let status = fixture.staticTexts["fixture-opt-in-status"]
    var cleanupObserved = false
    defer {
      if !cleanupObserved && fixtureIsRunning(fixture) {
        fixture.activate()
        let cancel = fixture.buttons["fixture-opt-in-cancel"]
        if cancel.exists && cancel.isEnabled { cancel.tap() }
        _ = waitForTerminal(status, timeout: 20)
      }
    }
    guard waitForLabel("waiting-for-files-opt-in", on: status, timeout: 15) else {
      throw FixtureTestError.fixtureNotRegistered
    }

    let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
    files.activate()
    let browse: XCUIElement
    do {
      browse = try unique(files.tabBars.buttons.matching(identifier: "Browse"), timeout: 8)
      if !browse.isSelected { browse.tap() }
      try reachBrowseLocationsRoot(in: files, browse: browse)
    } catch {
      _ = captureFilesIfForeground(files, named: "FilesBrowseRootFailure")
      throw error
    }
    let priorEditButtons = files.buttons.matching(Self.editLabel).count
    let more: XCUIElement
    do {
      guard captureFilesIfForeground(files, named: "FilesLocationsRootBeforeMore") else {
        throw FixtureTestError.unresolvedLocationsMore
      }
      more = try locationsRootMore(in: files, browse: browse)
    } catch {
      _ = captureFilesIfForeground(files, named: "FilesLocationsRootMoreFailure")
      throw error
    }
    more.tap()
    do {
      try selectLocationsEdit(in: files, priorEditButtons: priorEditButtons).tap()
    } catch {
      _ = captureOverflowIfForeground(files)
      throw error
    }

    if observationOnly {
      // The harness takes a public simctl capture before any further AX query.
      // This records only a returned exact action, never an enabled location.
      recordObservation("FILES_POST_EDIT_ACTION_V1 exact-edit-tap-returned")
      Thread.sleep(forTimeInterval: 22)
      recordPostEditState(files)
      let screenshot = XCTAttachment(screenshot: files.screenshot())
      screenshot.name = "FilesLocationsEdit"
      screenshot.lifetime = .keepAlways
      add(screenshot)
      let domainPresent = registeredDomainReceipt(fixture) != nil
      cleanupObserved = cancelObservation(fixture, status: status)
      XCTAssertTrue(domainPresent, "The fixture domain was not present after Files edit mode.")
      XCTAssertTrue(cleanupObserved, "The exact fixture domain absence was not observed.")
      return
    }

    if registeredDomainReceipt(fixture) != "domain-present enabled=true expectedName=true" {
      files.activate()
      try enableFixtureSwitch(in: files)
    }

    guard fixtureIsRunning(fixture) else { throw FixtureTestError.fixtureProcessEnded }
    fixture.activate()
    try unique(fixture.buttons.matching(identifier: "fixture-opt-in-continue"), timeout: 5).tap()
    guard waitForTerminal(status, timeout: 55) else {
      throw FixtureTestError.terminalReceiptMissing
    }
    cleanupObserved =
      status.label == "completed-and-removed"
      || status.label == "request-failed-domain-absent"
    let receipt = fixture.staticTexts["fixture-opt-in-request-receipt"]
    if receipt.exists {
      let label = receipt.label
      let pattern =
        #"^(completed|request-timeout|unrecognized|failed (NSFileProviderErrorDomain|NSCocoaErrorDomain|NSPOSIXErrorDomain|NSURLErrorDomain|other) -?[0-9]+)$"#
      if label.range(of: pattern, options: .regularExpression) != nil {
        recordObservation("FILES_OPT_IN_MANAGER_V1 \(label)")
      }
    }
    XCTAssertEqual(status.label, "completed-and-removed")
  }

  @MainActor
  private func enableFixtureSwitch(in files: XCUIApplication) throws {
    let name = "Raiun Files Rehearsal"
    let labelledSwitch = files.switches.matching(identifier: name)
    let toggle: XCUIElement
    if labelledSwitch.firstMatch.waitForExistence(timeout: 4) {
      toggle = try unique(labelledSwitch, timeout: 0)
    } else {
      let row = try unique(files.cells.containing(.staticText, identifier: name), timeout: 4)
      toggle = try unique(row.switches, timeout: 3)
    }
    guard toggle.value as? String == "0" else {
      throw FixtureTestError.unknownInitialSwitchState
    }
    toggle.tap()
    let enabled = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value == %@", "1"), object: toggle)
    guard XCTWaiter.wait(for: [enabled], timeout: 5) == .completed else {
      throw FixtureTestError.fixtureSwitchDidNotEnable
    }
    try unique(files.buttons.matching(identifier: "Done"), timeout: 5).tap()
  }

  @MainActor
  func testPreviewSyntheticDocumentFromFiles() throws {
    continueAfterFailure = false
    executionTimeAllowance = 360
    let fixture = XCUIApplication()
    fixture.launchArguments = [
      "--raiun-files-fixture-ui-enable", "--raiun-files-fixture-post-failure-metadata",
      "83efc813-88af-412c-be90-798e0bcb8109",
    ]
    fixture.launch()
    let status = fixture.staticTexts["fixture-opt-in-status"]
    let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
    var cleanupObserved = false
    var captured = false
    defer {
      if !captured { _ = captureFilesIfForeground(files, named: "FilesFixtureDocument") }
      if !cleanupObserved && fixtureIsRunning(fixture) {
        _ = cancelObservation(fixture, status: status)
      }
    }
    guard waitForLabel("waiting-for-files-opt-in", on: status, timeout: 15) else {
      throw FixtureTestError.fixtureNotRegistered
    }
    files.activate()
    let browse = try unique(files.tabBars.buttons.matching(identifier: "Browse"), timeout: 8)
    if !browse.isSelected { browse.tap() }
    try reachBrowseLocationsRoot(in: files, browse: browse)
    try visibleFixtureRow(["FilesFixture", "Raiun Files Rehearsal"], in: files).tap()
    recordObservation("FILES_DIRECT_PREVIEW_V1 opened-fixture-location")
    let folder: XCUIElement
    do {
      folder = try visibleFixtureRow(["Sample Folder"], in: files, timeout: 25)
    } catch {
      captured = captureFilesIfForeground(files, named: "FilesFixtureDocument")
      cleanupObserved = cancelObservation(fixture, status: status, probeMetadata: true)
      throw error
    }
    recordObservation("FILES_DIRECT_PREVIEW_V1 exact-sample-folder-visible")
    folder.tap()
    recordObservation("FILES_DIRECT_PREVIEW_V1 opened-sample-folder")
    try visibleFixtureRow(["Synthetic.txt", "Synthetic"], in: files).tap()
    recordObservation("FILES_DIRECT_PREVIEW_V1 tapped-synthetic-document")
    let payload = "Raiun File Provider synthetic rehearsal."
    let spellings = [payload, payload + "\n"]
    let text = files.descendants(matching: .any).matching(
      NSPredicate(format: "label IN %@ OR value IN %@", spellings, spellings)
    )
    let textObserved = text.firstMatch.waitForExistence(timeout: 25)
    recordObservation("FILES_DIRECT_PREVIEW_V1 exact-preview-text=\(textObserved)")
    captured = captureFilesIfForeground(files, named: "FilesFixtureDocument")
    cleanupObserved = cancelObservation(fixture, status: status)
    recordObservation("FILES_DIRECT_PREVIEW_V1 exact-domain-absent=\(cleanupObserved)")
    XCTAssertTrue(textObserved, "The synthetic document's exact preview text was not observed.")
    XCTAssertTrue(cleanupObserved, "The fixture did not confirm exact domain removal.")
  }

  #if RAIUN_FIXTURE_ROOT_SENTINEL
    @MainActor
    func testObserveRootSentinel() throws {
      continueAfterFailure = false
      executionTimeAllowance = 360
      let fixture = XCUIApplication()
      fixture.launchArguments = [
        "--raiun-files-fixture-ui-enable", "--raiun-files-fixture-post-failure-metadata",
        "83efc813-88af-412c-be90-798e0bcb8109",
      ]
      fixture.launch()
      let status = fixture.staticTexts["fixture-opt-in-status"]
      let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
      var cleanupAttempted = false
      defer {
        if !cleanupAttempted { _ = cancelObservation(fixture, status: status) }
      }
      let registered = waitForLabel("waiting-for-files-opt-in", on: status, timeout: 15)
      recordObservation("FILES_ROOT_SENTINEL_V1 registration-ready=\(registered)")
      guard registered else { throw FixtureTestError.fixtureNotRegistered }

      files.activate()
      let browse = try unique(files.tabBars.buttons.matching(identifier: "Browse"), timeout: 8)
      if !browse.isSelected { browse.tap() }
      try reachBrowseLocationsRoot(in: files, browse: browse)
      try visibleFixtureRow(["FilesFixture", "Raiun Files Rehearsal"], in: files).tap()
      recordObservation("FILES_ROOT_SENTINEL_V1 opened-fixture-location")

      let folderLabels = ["Sample Folder"]
      let initialFolder = try? visibleFixtureRow(folderLabels, in: files, timeout: 25)
      let sentinel = try? visibleFixtureRow(
        ["Raiun Root Sentinel.txt", "Raiun Root Sentinel"], in: files, timeout: 5)
      let folder = initialFolder ?? (try? visibleFixtureRow(folderLabels, in: files, timeout: 1))
      recordObservation(
        "FILES_ROOT_SENTINEL_V1 root-sentinel-visible=\(sentinel != nil) sample-folder-visible=\(folder != nil)"
      )

      var childVisible = false
      var exactPreview = false
      if let folder {
        folder.tap()
        recordObservation("FILES_ROOT_SENTINEL_V1 opened-sample-folder")
        if let child = try? visibleFixtureRow(["Synthetic.txt", "Synthetic"], in: files) {
          childVisible = true
          child.tap()
          let payload = "Raiun File Provider synthetic rehearsal."
          let spellings = [payload, payload + "\n"]
          let text = files.descendants(matching: .any).matching(
            NSPredicate(format: "label IN %@ OR value IN %@", spellings, spellings))
          exactPreview = text.firstMatch.waitForExistence(timeout: 25)
        }
      }
      recordObservation(
        "FILES_ROOT_SENTINEL_V1 nested-document-visible=\(childVisible) exact-nested-preview=\(exactPreview)"
      )

      cleanupAttempted = true
      let removed = cancelObservation(fixture, status: status, probeMetadata: folder == nil)
      recordObservation("FILES_ROOT_SENTINEL_V1 exact-domain-absent=\(removed)")
      XCTAssertTrue(removed, "The fixture did not confirm exact domain removal.")
      XCTAssertNotNil(sentinel, "Files did not show the exact synthetic root sentinel.")
      XCTAssertNotNil(folder, "Files did not show the exact sample folder.")
      XCTAssertTrue(childVisible, "Files did not show the exact nested synthetic document.")
      XCTAssertTrue(exactPreview, "Files did not show the exact nested synthetic text.")
    }
  #endif

  #if RAIUN_FIXTURE_ROOT_SENTINEL
    private enum EnablementError: Error {
      case editStateUnverified, domainStateUnverified, switchMissingOrAmbiguous, switchNotOff
      case switchDidNotTurnOff, switchDidNotTurnOn, domainNotEnabledAfterDone
    }

    @MainActor
    func testObserveDomainEnablement() throws {
      continueAfterFailure = false
      executionTimeAllowance = 360
      let fixture = XCUIApplication()
      fixture.launchArguments = [
        "--raiun-files-fixture-ui-enable", "--raiun-files-fixture-post-failure-metadata",
        "--raiun-files-fixture-sentinel-metadata", "--raiun-files-fixture-final-domain",
        "83efc813-88af-412c-be90-798e0bcb8109",
      ]
      fixture.launch()
      let status = fixture.staticTexts["fixture-opt-in-status"]
      let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
      var cleanupAttempted = false
      defer {
        if !cleanupAttempted {
          let removed = cancelObservation(fixture, status: status)
          recordObservation("FILES_ENABLEMENT_V1 exact-domain-absent=\(removed)")
        }
      }
      guard waitForLabel("waiting-for-files-opt-in", on: status, timeout: 15) else {
        throw FixtureTestError.fixtureNotRegistered
      }
      let browse = try enableFixtureThroughFiles(fixture, files: files)

      var rootChildVisible = false
      var visibilityError: (any Error)?
      do {
        try reachBrowseLocationsRoot(in: files, browse: browse)
        try visibleFixtureRow(Self.enablementLabels, in: files).tap()
        recordObservation("FILES_ENABLEMENT_V1 opened-fixture-location")
        rootChildVisible =
          (try? visibleFixtureRow(["Sample Folder"], in: files, timeout: 25)) != nil
      } catch {
        visibilityError = error
      }
      recordObservation("FILES_ENABLEMENT_V1 root-child-visible=\(rootChildVisible)")
      _ = captureFilesIfForeground(files, named: "FilesFixtureDocument")
      cleanupAttempted = true
      let removed = cancelObservation(
        fixture, status: status, probeMetadata: !rootChildVisible,
        includeSentinel: !rootChildVisible,
        finishDomainObservation: true)
      let state = finalDomainState(in: fixture)
      recordObservation("FILES_ENABLEMENT_V1 stage=after-done domain=\(state)")
      recordObservation("FILES_ENABLEMENT_V1 exact-domain-absent=\(removed)")
      XCTAssertTrue(removed, "The fixture did not confirm exact domain removal.")
      if let visibilityError { throw visibilityError }
      XCTAssertTrue(rootChildVisible, "The enabled fixture did not show the exact Sample Folder.")
      guard state == "enabled" else { throw EnablementError.domainNotEnabledAfterDone }
    }

    @MainActor
    private func enableFixtureThroughFiles(_ fixture: XCUIApplication, files: XCUIApplication)
      throws
      -> XCUIElement
    {
      _ = readEnablement(fixture, stage: "before-files")

      files.activate()
      let browse = try unique(files.tabBars.buttons.matching(identifier: "Browse"), timeout: 8)
      if !browse.isSelected { browse.tap() }
      try reachBrowseLocationsRoot(in: files, browse: browse)
      let priorEditButtons = files.buttons.matching(Self.editLabel).count
      try locationsRootMore(in: files, browse: browse).tap()
      try selectLocationsEdit(in: files, priorEditButtons: priorEditButtons).tap()
      _ = try enablementDoneButton(in: files)
      _ = captureFilesIfForeground(files, named: "FilesLocationsEdit")

      guard let enabledInEdit = readEnablement(fixture, stage: "in-edit") else {
        throw EnablementError.domainStateUnverified
      }
      files.activate()
      _ = try enablementDoneButton(in: files)
      if enabledInEdit {
        recordObservation("FILES_ENABLEMENT_V1 action=already-enabled")
      } else {
        try enableExactFixtureSwitch(in: files)
      }

      try enablementDoneButton(in: files).tap()
      return browse
    }

    @MainActor
    func testObserveDocumentPickerVisibility() throws {
      try observeDocumentPicker(exactRoot: false)
    }

    @MainActor
    func testObserveExactRootDocumentPickerVisibility() throws {
      try observeDocumentPicker(exactRoot: true)
    }

    @MainActor
    func testRequestDirectRootSentinelHydration() throws {
      continueAfterFailure = false
      executionTimeAllowance = 360
      let fixture = XCUIApplication()
      fixture.launchArguments = [
        "--raiun-files-fixture-ui-enable", "--raiun-files-fixture-direct-root-hydration",
        "83efc813-88af-412c-be90-798e0bcb8109",
      ]
      fixture.launch()
      let status = fixture.staticTexts["fixture-opt-in-status"]
      var submitted = false
      defer {
        if !submitted {
          let cancel = fixture.buttons.matching(identifier: "fixture-opt-in-cancel")
          if fixture.state == .runningForeground, cancel.count == 1,
            cancel.firstMatch.isEnabled, cancel.firstMatch.isHittable
          {
            cancel.firstMatch.tap()
          }
          _ = recordRootHydrationCleanup(fixture, status: status)
        }
      }
      // Leave room for the bounded absence recheck and initial registration readback.
      guard waitForLabel("waiting-for-files-opt-in", on: status, timeout: 20) else {
        throw FixtureTestError.fixtureNotRegistered
      }
      let enabled = readEnablement(fixture, stage: "direct-root-hydration") == true
      recordObservation("FILES_ROOT_HYDRATION_V1 preenabled-domain=\(enabled)")
      guard enabled else { throw EnablementError.domainStateUnverified }

      let submit = try unique(
        fixture.buttons.matching(identifier: "fixture-opt-in-request-root-sentinel"), timeout: 4)
      guard submit.isEnabled, submit.isHittable else { throw FixtureTestError.fixtureNotRegistered }
      submitted = true
      submit.tap()
      let result = fixture.staticTexts.matching(identifier: "fixture-opt-in-request-receipt")
      let available = result.firstMatch.waitForExistence(timeout: 40) && result.count == 1
      let label = available ? result.firstMatch.label : "unverified"
      let pattern =
        #"^(completed|request-timeout|unrecognized|failed (NSFileProviderErrorDomain|NSCocoaErrorDomain|NSPOSIXErrorDomain|NSURLErrorDomain|other) -?[0-9]+)$"#
      let manager = label.range(of: pattern, options: .regularExpression) != nil ? label : "unverified"
      recordObservation("FILES_ROOT_HYDRATION_V1 manager=\(manager)")
      let causes = fixture.staticTexts.matching(identifier: "fixture-root-hydration-causes")
      let value = causes.count == 1 ? causes.firstMatch.label : "unobserved"
      let code = #"(?:NSFileProviderErrorDomain|NSCocoaErrorDomain|NSPOSIXErrorDomain|NSURLErrorDomain):-?[0-9]+"#
      let causePattern = "\\A(?:none|unavailable|unobserved|\(code)(?:,\(code))?)\\z"
      let checked = value.range(of: causePattern, options: .regularExpression) != nil
      recordObservation("FILES_ROOT_HYDRATION_V1 nested-causes=\(checked ? value : "unobserved")")
      let forward = fixture.staticTexts.matching(identifier: "fixture-root-hydration-forward-error")
      if forward.count == 1 {
        let value = forward.firstMatch.label
        let pattern = #"\A(?:unavailable|(?:NSFileProviderErrorDomain|NSCocoaErrorDomain|NSPOSIXErrorDomain):-?[0-9]+)\z"#
        let checked = value.range(of: pattern, options: .regularExpression) != nil
        recordObservation(
          "FILES_ROOT_HYDRATION_V1 addressability-forward-system-error=\(checked ? value : "unavailable")")
      }
      let removed = recordRootHydrationCleanup(fixture, status: status)
      XCTAssertTrue(removed, "The synthetic root hydration domain was not confirmed absent.")
      XCTAssertEqual(manager, "completed", "The direct root sentinel request did not complete.")
    }

    @MainActor
    private func recordRootHydrationCleanup(_ fixture: XCUIApplication, status: XCUIElement) -> Bool {
      let terminal = XCTNSPredicateExpectation(
        predicate: NSPredicate(
          format: "label IN %@",
          [
            "completed-and-removed", "request-failed-domain-absent", "cleanup-failed",
            "cleanup-timeout-unverified", "cleanup-unverified",
          ]),
        object: status)
      let finished = XCTWaiter.wait(for: [terminal], timeout: 42) == .completed
      let receipt = fixture.staticTexts.matching(identifier: "fixture-root-hydration-cleanup-stage")
      let stage = receipt.count == 1 ? receipt.firstMatch.label : ""
      let allowedStages = [
        "registration-not-owned", "before-remove-absent", "before-remove-readback-timeout",
        "before-remove-readback-unverified", "remove-timeout", "remove-failed",
        "after-remove-readback-timeout", "after-remove-readback-unverified", "after-remove-absent",
      ]
      let checkedStage = allowedStages.contains(stage) ? stage : "unobserved"
      recordObservation("FILES_ROOT_HYDRATION_V1 cleanup-stage=\(checkedStage)")
      let expected = finished
        && ["completed-and-removed", "request-failed-domain-absent"].contains(status.label)
      let absent = expected && readFocusedDomainState(fixture) == "domain-absent"
      recordObservation("FILES_ROOT_HYDRATION_V1 cleanup-terminal=\(finished) exact-domain-absent=\(absent)")
      return absent
    }

    @MainActor
    func testObserveFocusedExactRootPickerWithRegisteredDomain() throws {
      try runFocusedExactRootPickerWithRegisteredDomain(childURLDiagnostic: false)
    }

    @MainActor
    func testObserveFocusedExactRootPickerWithRegisteredDomainAndChildURLDiagnostic() throws {
      try runFocusedExactRootPickerWithRegisteredDomain(childURLDiagnostic: true)
    }

    @MainActor
    func testObserveFocusedExactRootPickerAfterOneRootSignal() throws {
      try runFocusedExactRootPickerWithRegisteredDomain(
        rootSignalDiagnostic: true, rootSignalRunNonce: UUID().uuidString.lowercased())
    }

    @MainActor
    private func runFocusedExactRootPickerWithRegisteredDomain(
      childURLDiagnostic: Bool = false, rootSignalDiagnostic: Bool = false,
      rootSignalRunNonce: String? = nil
    ) throws {
      continueAfterFailure = false
      executionTimeAllowance = 360
      let fixture = XCUIApplication()
      fixture.launchArguments = [
        "--raiun-files-fixture-ui-enable", "--raiun-files-fixture-document-picker-root",
      ]
      if childURLDiagnostic {
        fixture.launchArguments += [
          "--raiun-files-fixture-child-url-diagnostic",
          "--raiun-files-fixture-sentinel-metadata",
        ]
      }
      if rootSignalDiagnostic {
        fixture.launchArguments.append("--raiun-files-fixture-root-signal-diagnostic")
      }
      fixture.launchArguments.append(rootSignalRunNonce ?? "83efc813-88af-412c-be90-798e0bcb8109")
      fixture.launch()
      let status = fixture.staticTexts["fixture-opt-in-status"]
      let signalReceipt = fixture.staticTexts["fixture-opt-in-root-signal-receipt"]
      if rootSignalDiagnostic {
        guard waitForLabel("root-signal-observer-ready", on: signalReceipt, timeout: 8) else {
          throw PickerObservationError.rootUnverified
        }
        recordObservation("FILES_PICKER_ROOT_SIGNAL_V1 observer-ready=true")
      }
      var pickerRequested = false
      var cleanupAttempted = false
      defer {
        if !cleanupAttempted {
          if pickerRequested {
            let dismissed = dismissFocusedObservedPicker(in: fixture, timeout: 5)
            recordObservation("FILES_PICKER_FOCUSED_V1 cleanup-picker-dismissed=\(dismissed)")
          }
          let removed = finishFocusedPickerObservation(fixture, status: status)
          recordObservation("FILES_PICKER_FOCUSED_V1 exact-domain-absent=\(removed)")
        }
      }
      guard waitForLabel("waiting-for-files-opt-in", on: status, timeout: 15) else {
        throw FixtureTestError.fixtureNotRegistered
      }

      guard readEnablement(fixture, stage: "focused-picker-preflight") == true else {
        recordObservation("FILES_PICKER_FOCUSED_V1 preenabled-domain=unverified-or-disabled")
        throw EnablementError.domainNotEnabledAfterDone
      }
      recordObservation("FILES_PICKER_FOCUSED_V1 preenabled-domain=true")
      try verifyPickerRoot(in: fixture)
      let open = try unique(
        fixture.buttons.matching(identifier: "fixture-opt-in-open-picker"), timeout: 4)
      guard fixture.state == .runningForeground, open.isHittable, open.isEnabled else {
        throw PickerObservationError.sheetUnverified
      }
      pickerRequested = true
      open.tap()
      recordObservation(
        "FILES_PICKER_FOCUSED_V1 picker-request-returned foreground=\(fixture.state == .runningForeground)"
      )

      let cancel: XCUIElement
      do {
        cancel = try waitForFocusedPickerCancel(in: fixture, timeout: 36)
      } catch {
        let captured = captureFilesIfForeground(fixture, named: "FilesPickerNavigationFailure")
        recordObservation("FILES_PICKER_FOCUSED_V1 failure-screenshot=\(captured)")
        recordFocusedPickerFailureState(in: fixture)
        throw error
      }
      recordFocusedPickerState(in: fixture, cancel: cancel)
      let providerReadyCancel = try recoverExactPickerRootIfLocal(
        in: fixture, captureLocalEvidence: true)
      do {
        try provePickerRoot(
          in: fixture, allowExactHeaderTitle: true, currentCancel: providerReadyCancel)
      } catch {
        let captured = captureFilesIfForeground(
          fixture, named: "FilesPickerAfterProviderTapFailure")
        recordObservation("FILES_PICKER_FOCUSED_V1 post-provider-root-screenshot=\(captured)")
        recordPickerAfterProviderFailure(in: fixture)
        throw error
      }

      let folder = pickerMatches(["Sample Folder"], in: fixture)
      let sentinel = pickerMatches(["Raiun Root Sentinel.txt", "Raiun Root Sentinel"], in: fixture)
      let exists = NSPredicate(format: "exists == true")
      let rowExpectations = [folder, sentinel].map {
        XCTNSPredicateExpectation(predicate: exists, object: $0.firstMatch)
      }
      _ = XCTWaiter.wait(for: rowExpectations, timeout: 25)
      try provePickerRoot(in: fixture, allowExactHeaderTitle: true)
      var folderVisible = folder.count == 1 && folder.firstMatch.isHittable
      var sentinelVisible = sentinel.count == 1 && sentinel.firstMatch.isHittable
      recordObservation(
        "FILES_PICKER_FOCUSED_V1 actual-root=exact-provider folder-visible=\(folderVisible) sentinel-visible=\(sentinelVisible)"
      )
      _ = captureFilesIfForeground(fixture, named: "FilesPickerRoot")
      if !childURLDiagnostic && (!folderVisible || !sentinelVisible) {
        if !rootSignalDiagnostic { throw PickerObservationError.rootUnverified }
      }

      var rootSignalSucceeded = true
      if rootSignalDiagnostic {
        try provePickerRoot(in: fixture, allowExactHeaderTitle: true)
        guard fixture.state == .runningForeground, let rootSignalRunNonce else {
          throw PickerObservationError.rootUnverified
        }
        let acknowledgment = postOneRootSignal(runNonce: rootSignalRunNonce)
        recordObservation("FILES_PICKER_ROOT_SIGNAL_V1 host-acknowledged=\(acknowledgment)")
        let signaledFolder = pickerMatches(["Sample Folder"], in: fixture)
        let signaledSentinel = pickerMatches(
          ["Raiun Root Sentinel.txt", "Raiun Root Sentinel"], in: fixture)
        let signaledExpectations = [signaledFolder, signaledSentinel].map {
          XCTNSPredicateExpectation(predicate: exists, object: $0.firstMatch)
        }
        _ = XCTWaiter.wait(for: signaledExpectations, timeout: 25)
        try provePickerRoot(in: fixture, allowExactHeaderTitle: true)
        folderVisible = signaledFolder.count == 1 && signaledFolder.firstMatch.isHittable
        sentinelVisible = signaledSentinel.count == 1 && signaledSentinel.firstMatch.isHittable
        recordObservation(
          "FILES_PICKER_ROOT_SIGNAL_V1 signaled-root=exact folder-visible=\(folderVisible) sentinel-visible=\(sentinelVisible)"
        )
        _ = captureFilesIfForeground(fixture, named: "FilesPickerRootAfterSignal")
        pickerRequested = true
        rootSignalSucceeded = acknowledgment
      }

      let dismissed = dismissObservedPicker(in: fixture)
      pickerRequested = !dismissed
      recordObservation("FILES_PICKER_FOCUSED_V1 dismissed=\(dismissed)")
      var metadataVerified: Bool?
      let removed: Bool
      if childURLDiagnostic {
        guard dismissed else { throw PickerObservationError.rootUnverified }
        recordObservation("FILES_PICKER_CHILD_URL_DIAGNOSTIC_V1 stage=picker-dismissed")
        fixture.activate()
        let metadataMatches = fixture.buttons.matching(
          identifier: "fixture-opt-in-child-url-diagnostic")
        if fixture.state == .runningForeground, metadataMatches.count == 1,
          metadataMatches.firstMatch.isEnabled, metadataMatches.firstMatch.isHittable
        {
          metadataMatches.firstMatch.tap()
          cleanupAttempted = true
          let receipt = fixture.staticTexts["fixture-opt-in-child-url-diagnostic-receipt"]
          let received = receipt.waitForExistence(timeout: 15)
          let label = received ? receipt.label : ""
          let roundTrip =
            #"(?:exact|reverse-mismatch|forward-(?:missing|timeout|(?:NSFileProviderErrorDomain|NSCocoaErrorDomain|NSPOSIXErrorDomain|other):-?[0-9]+)|reverse-(?:missing|timeout|(?:NSFileProviderErrorDomain|NSCocoaErrorDomain|NSPOSIXErrorDomain|other):-?[0-9]+))"#
          let pattern = "\\Aroot=\(roundTrip) folder=\(roundTrip) sentinel=\(roundTrip)\\z"
          metadataVerified = label.range(of: pattern, options: .regularExpression) != nil
          recordObservation(
            "FILES_PICKER_CHILD_URL_DIAGNOSTIC_V1 result=\(metadataVerified == true ? label : "unverified")"
          )
          let terminal = waitForLabel("request-failed-domain-absent", on: status, timeout: 20)
          recordObservation("FILES_PICKER_CHILD_URL_DIAGNOSTIC_V1 cleanup-terminal=\(terminal)")
          removed = terminal && readFocusedDomainState(fixture) == "domain-absent"
          recordObservation("FILES_PICKER_CHILD_URL_DIAGNOSTIC_V1 exact-domain-absent=\(removed)")
        } else {
          recordObservation("FILES_PICKER_CHILD_URL_DIAGNOSTIC_V1 result=control-unverified")
          cleanupAttempted = true
          removed = finishFocusedPickerObservation(fixture, status: status)
        }
      } else {
        if rootSignalDiagnostic {
          fixture.activate()
          let received = signalReceipt.waitForExistence(timeout: 5)
          rootSignalSucceeded =
            rootSignalSucceeded && received && signalReceipt.label == "root-signalled"
          recordObservation(
            "FILES_PICKER_ROOT_SIGNAL_V1 callback-succeeded=\(rootSignalSucceeded)"
          )
        }
        cleanupAttempted = true
        removed = finishFocusedPickerObservation(fixture, status: status)
      }
      recordObservation("FILES_PICKER_FOCUSED_V1 exact-domain-absent=\(removed)")
      XCTAssertTrue(dismissed, "The synthetic picker did not close.")
      XCTAssertTrue(removed, "The fixture did not confirm exact domain removal.")
      XCTAssertTrue(folderVisible, "The picker did not show the exact Sample Folder.")
      XCTAssertTrue(sentinelVisible, "The picker did not show the exact root sentinel.")
      if childURLDiagnostic {
        XCTAssertTrue(
          metadataVerified == true, "The exact child URL metadata receipt was unverified.")
      }
      if rootSignalDiagnostic {
        XCTAssertTrue(
          rootSignalSucceeded, "The bounded exact-root signal callback did not succeed.")
      }
    }

    @MainActor
    private func recordFocusedPickerFailureState(in fixture: XCUIApplication) {
      let cancel = fixture.navigationBars.buttons.matching(identifier: "Cancel")
      let root = fixture.navigationBars.matching(
        NSPredicate(
          format: "label IN %@ OR identifier IN %@", Self.enablementLabels, Self.enablementLabels))
      let local = fixture.navigationBars.matching(
        NSPredicate(format: "label == %@ OR identifier == %@", "On My iPhone", "On My iPhone"))
      recordObservation(
        "FILES_PICKER_FOCUSED_V1 readiness-failure foreground=\(fixture.state == .runningForeground) cancel-count=\(min(cancel.count, 9)) cancel-hittable=\(cancel.count == 1 && cancel.firstMatch.isHittable) provider-root-bars=\(min(root.count, 9)) local-root-bars=\(min(local.count, 9))"
      )
    }

    @MainActor
    private func finishFocusedPickerObservation(
      _ fixture: XCUIApplication, status: XCUIElement
    ) -> Bool {
      guard fixtureIsRunning(fixture) else {
        recordObservation("FILES_PICKER_FOCUSED_V1 cleanup-status=fixture-not-running")
        return false
      }
      fixture.activate()
      let cancel = fixture.buttons.matching(identifier: "fixture-opt-in-cancel")
      guard cancel.count == 1, cancel.firstMatch.isHittable, cancel.firstMatch.isEnabled else {
        recordObservation("FILES_PICKER_FOCUSED_V1 cleanup-status=cancel-control-unverified")
        return false
      }
      cancel.firstMatch.tap()
      let terminal = XCTNSPredicateExpectation(
        predicate: NSPredicate(
          format: "label IN %@",
          [
            "request-failed-domain-absent", "cleanup-failed", "cleanup-timeout-unverified",
            "cleanup-unverified",
          ]),
        object: status)
      let cleanupTimeout: TimeInterval
      if fixture.launchArguments.contains("--raiun-files-fixture-root-signal-diagnostic") {
        cleanupTimeout = 30
      } else {
        cleanupTimeout = 20
      }
      let completed = XCTWaiter.wait(for: [terminal], timeout: cleanupTimeout) == .completed
      recordObservation("FILES_PICKER_FOCUSED_V1 cleanup-status-terminal=\(completed)")
      let receipt = readFocusedDomainState(fixture)
      recordObservation("FILES_PICKER_FOCUSED_V1 cleanup-domain-readback=\(receipt)")
      let statusIsUnverified = ["cleanup-timeout-unverified", "cleanup-unverified"].contains(
        status.label)
      return !statusIsUnverified && receipt == "domain-absent"
    }

    @MainActor
    private func postOneRootSignal(runNonce: String) -> Bool {
      let requestName = "local.raiun.rehearsal.files.dec09.root-signal.request.\(runNonce)"
      let acknowledgmentName = "local.raiun.rehearsal.files.dec09.root-signal.ack.\(runNonce)"
      let acknowledgment = DispatchSemaphore(value: 0)
      var token: Int32 = 0
      let registration = acknowledgmentName.withCString { name in
        notify_register_dispatch(name, &token, DispatchQueue.global(qos: .userInitiated)) { _ in
          acknowledgment.signal()
        }
      }
      guard registration == 0 else {
        recordObservation("FILES_PICKER_ROOT_SIGNAL_V1 acknowledgment-observer=unavailable")
        return false
      }
      defer { _ = notify_cancel(token) }
      let posted = requestName.withCString { notify_post($0) } == 0
      guard posted else {
        recordObservation("FILES_PICKER_ROOT_SIGNAL_V1 request-posted=false")
        return false
      }
      let acknowledged = acknowledgment.wait(timeout: .now() + .seconds(15)) == .success
      recordObservation(
        "FILES_PICKER_ROOT_SIGNAL_V1 request-posted=true acknowledgment=\(acknowledged)"
      )
      return acknowledged
    }

    @MainActor
    private func readFocusedDomainState(_ fixture: XCUIApplication) -> String {
      fixture.activate()
      let button = fixture.buttons.matching(identifier: "fixture-opt-in-read-domain")
      let receipt = fixture.staticTexts.matching(identifier: "fixture-opt-in-domain-receipt")
      guard fixture.state == .runningForeground, button.count == 1, button.firstMatch.isHittable,
        button.firstMatch.isEnabled, receipt.count == 1,
        let prior = (receipt.firstMatch.value as? String).flatMap(Int.init),
        (0..<10).contains(prior)
      else { return "unverified" }
      button.firstMatch.tap()
      let refreshed = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "exists == true AND value == %@", String(prior + 1)),
        object: receipt.firstMatch)
      guard XCTWaiter.wait(for: [refreshed], timeout: 8) == .completed else { return "unverified" }
      let label = receipt.firstMatch.label
      return [
        "domain-absent", "domain-query-failed",
        "domain-present enabled=true expectedName=true",
        "domain-present enabled=false expectedName=true",
      ].contains(label) ? label : "unverified"
    }

    @MainActor
    private func recordFocusedPickerState(in fixture: XCUIApplication, cancel: XCUIElement) {
      let rootTitles = fixture.navigationBars.matching(
        NSPredicate(
          format: "label IN %@ OR identifier IN %@", Self.enablementLabels, Self.enablementLabels))
      let headerRoot = pickerHeaderTitle(Self.enablementLabels, in: fixture, cancel: cancel)
      let locations = pickerMatches(["Locations"], in: fixture).count
      let local = pickerHeaderTitle(["On My iPhone"], in: fixture, cancel: cancel)
      let localEmpty = pickerMatches(["On My iPhone is Empty"], in: fixture).count
      let folder = pickerMatches(["Sample Folder"], in: fixture)
      let sentinel = pickerMatches(["Raiun Root Sentinel.txt", "Raiun Root Sentinel"], in: fixture)
      let state =
        fixture.state == .runningForeground && cancel.isHittable && cancel.isEnabled
        ? "foreground" : "unverified"
      recordObservation(
        "FILES_PICKER_FOCUSED_V1 presented-state=\(state) named-root-bars=\(min(rootTitles.count, 9)) root-header=\(headerRoot) locations=\(min(locations, 9)) local-header=\(local) local-empty=\(min(localEmpty, 9)) folder-rows=\(min(folder.count, 9)) sentinel-rows=\(min(sentinel.count, 9))"
      )
    }

    @MainActor
    private func observeDocumentPicker(exactRoot: Bool) throws {
      continueAfterFailure = false
      executionTimeAllowance = 360
      let fixture = XCUIApplication()
      fixture.launchArguments = [
        "--raiun-files-fixture-ui-enable",
        exactRoot
          ? "--raiun-files-fixture-document-picker-root"
          : "--raiun-files-fixture-document-picker",
        "83efc813-88af-412c-be90-798e0bcb8109",
      ]
      fixture.launch()
      let status = fixture.staticTexts["fixture-opt-in-status"]
      let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
      var cleanupAttempted = false
      var pickerRequested = false
      defer {
        if !cleanupAttempted {
          if pickerRequested { _ = dismissObservedPicker(in: fixture) }
          let removed = cancelObservation(fixture, status: status, requireHittableCancel: true)
          recordObservation("FILES_PICKER_V1 exact-domain-absent=\(removed)")
        }
      }
      guard waitForLabel("waiting-for-files-opt-in", on: status, timeout: 15) else {
        throw FixtureTestError.fixtureNotRegistered
      }
      _ = try enableFixtureThroughFiles(fixture, files: files)
      guard readEnablement(fixture, stage: "picker-before-open") == true else {
        throw EnablementError.domainNotEnabledAfterDone
      }

      if exactRoot { try verifyPickerRoot(in: fixture) }
      let open = try unique(
        fixture.buttons.matching(identifier: "fixture-opt-in-open-picker"), timeout: 4)
      guard open.isHittable, open.isEnabled else { throw PickerObservationError.sheetUnverified }
      pickerRequested = true
      open.tap()
      do {
        if exactRoot {
          // A directoryURL hint can fall back to the stock local view.
          _ = try pickerCancel(in: fixture, timeout: 8)
          _ = try recoverExactPickerRootIfLocal(in: fixture)
        } else {
          try reachPickerLocations(in: fixture)
          recordObservation("FILES_PICKER_V1 locations-proved")
          _ = captureFilesIfForeground(fixture, named: "FilesPickerLocations")
          try visibleFixtureRow(Self.enablementLabels, in: fixture).tap()
          recordObservation("FILES_PICKER_V1 fixture-location-tap-returned")
        }
        try provePickerRoot(in: fixture, allowExactHeaderTitle: exactRoot)
        recordObservation("FILES_PICKER_V1 fixture-root-proved")
      } catch {
        _ = captureFilesIfForeground(fixture, named: "FilesPickerNavigationFailure")
        throw error
      }

      let folder = pickerMatches(["Sample Folder"], in: fixture)
      let sentinel = pickerMatches(["Raiun Root Sentinel.txt", "Raiun Root Sentinel"], in: fixture)
      let exists = NSPredicate(format: "exists == true")
      let rows = [folder, sentinel].map {
        XCTNSPredicateExpectation(predicate: exists, object: $0.firstMatch)
      }
      _ = XCTWaiter.wait(for: rows, timeout: 25)
      try provePickerRoot(in: fixture, allowExactHeaderTitle: exactRoot)
      let folderVisible = folder.count == 1
      let sentinelVisible = sentinel.count == 1
      recordObservation(
        "FILES_PICKER_V1 folder-exact=\(min(folder.count, 9)) sentinel-exact=\(min(sentinel.count, 9))"
      )
      _ = captureFilesIfForeground(fixture, named: "FilesPickerRoot")
      let dismissed = dismissObservedPicker(in: fixture)
      pickerRequested = !dismissed
      recordObservation("FILES_PICKER_V1 dismissed=\(dismissed)")
      cleanupAttempted = true
      let removed = cancelObservation(fixture, status: status, requireHittableCancel: true)
      recordObservation("FILES_PICKER_V1 exact-domain-absent=\(removed)")
      XCTAssertTrue(dismissed, "The synthetic picker did not close.")
      XCTAssertTrue(removed, "The fixture did not confirm exact domain removal.")
      XCTAssertTrue(folderVisible, "The picker did not show the exact Sample Folder.")
      XCTAssertTrue(sentinelVisible, "The picker did not show the exact root sentinel.")
    }

    @MainActor
    private func verifyPickerRoot(in fixture: XCUIApplication) throws {
      let prepare = try unique(
        fixture.buttons.matching(identifier: "fixture-opt-in-verify-picker-root"), timeout: 4)
      guard prepare.isEnabled, prepare.isHittable else {
        throw PickerObservationError.rootUnverified
      }
      prepare.tap()
      let receipt = fixture.staticTexts["fixture-opt-in-picker-root-receipt"]
      let verified = receipt.waitForExistence(timeout: 10) && receipt.label == "exact-root"
      recordObservation("FILES_PICKER_V1 manager-root-verified=\(verified)")
      guard verified else { throw PickerObservationError.rootUnverified }
    }

    private enum PickerObservationError: Error {
      case sheetUnverified, locationsUnverified, rootUnverified
    }

    @MainActor
    private func pickerMatches(_ labels: [String], in fixture: XCUIApplication) -> XCUIElementQuery
    {
      fixture.staticTexts.matching(
        NSPredicate(format: "label IN %@ OR identifier IN %@", labels, labels))
    }

    @MainActor
    private func reachPickerLocations(in fixture: XCUIApplication) throws {
      _ = try pickerCancel(in: fixture, timeout: 8)
      let locations = pickerMatches(["Locations"], in: fixture)
      let stockLocal = pickerMatches(["On My iPhone"], in: fixture)
      if locations.count != 1 || stockLocal.count != 1 {
        // Some picker versions start in Recents. Only the exact public Browse control is allowed.
        let tab = fixture.tabBars.buttons.matching(identifier: "Browse")
        let query = tab.count == 0 ? fixture.buttons.matching(identifier: "Browse") : tab
        let browse = try unique(query, timeout: 4)
        guard browse.isHittable, browse.isEnabled else {
          throw PickerObservationError.locationsUnverified
        }
        browse.tap()
        retapBrowseFromPickerLocalStorage(in: fixture, locations: locations)
      }
      guard locations.firstMatch.waitForExistence(timeout: 5), locations.count == 1,
        stockLocal.count == 1
      else { throw PickerObservationError.locationsUnverified }
      _ = try pickerCancel(in: fixture, timeout: 0)
    }

    @MainActor
    private func retapBrowseFromPickerLocalStorage(
      in fixture: XCUIApplication, locations: XCUIElementQuery
    ) {
      guard fixture.state == .runningForeground, locations.count == 0 else { return }
      let local = fixture.navigationBars.matching(
        NSPredicate(format: "label == %@ OR identifier == %@", "On My iPhone", "On My iPhone"))
      guard local.count == 1 else { return }
      let modalCancel = local.firstMatch.buttons.matching(identifier: "Cancel")
      let browse = fixture.tabBars.buttons.matching(identifier: "Browse")
      guard modalCancel.count == 1, modalCancel.firstMatch.isHittable, browse.count == 1 else {
        return
      }
      let selected = browse.firstMatch
      guard selected.isSelected, selected.isHittable, selected.isEnabled else { return }
      recordObservation("FILES_PICKER_V1 browse-retap-from-on-my-iphone")
      selected.tap()
    }

    @MainActor
    private func recoverExactPickerRootIfLocal(
      in fixture: XCUIApplication, captureLocalEvidence: Bool = false
    ) throws -> XCUIElement? {
      let cancel = try verifiedPickerCancel(in: fixture)
      let localEmpty = pickerMatches(["On My iPhone is Empty"], in: fixture)
      let localTitle = pickerHeaderTitle(["On My iPhone"], in: fixture, cancel: cancel)
      let emptyVisible = localEmpty.count == 1 && localEmpty.firstMatch.isHittable
      let locations = pickerMatches(["Locations"], in: fixture)
      let browse = fixture.tabBars.buttons.matching(identifier: "Browse")
      let selectedBrowse =
        browse.count == 1 && browse.firstMatch.isSelected
        && browse.firstMatch.isHittable
      recordObservation(
        "FILES_PICKER_V1 local-title=\(localTitle) local-empty=\(emptyVisible) browse-selected=\(selectedBrowse) locations=\(min(locations.count, 9))"
      )
      guard localTitle, emptyVisible, selectedBrowse, locations.count == 0 else { return nil }
      if captureLocalEvidence {
        let captured = captureFilesIfForeground(fixture, named: "FilesPickerLocalHeader")
        recordObservation("FILES_PICKER_FOCUSED_V1 local-header-screenshot=\(captured)")
        guard captured else { throw PickerObservationError.rootUnverified }
        // On iOS 27 the history Back button returned to Recents. Try the
        // selected Browse control while the exact stock local page is visible.
        try tapBrowseFromExactPickerLocalPage(in: fixture)
      } else {
        try tapVerifiedPickerBack(in: fixture)
      }

      let locationsAfterNavigation = pickerMatches(["Locations"], in: fixture)
      let stockLocal = pickerMatches(["On My iPhone"], in: fixture)
      let reachedLocations = locationsAfterNavigation.firstMatch.waitForExistence(timeout: 5)
      if captureLocalEvidence {
        let captured = captureFilesIfForeground(fixture, named: "FilesPickerAfterBrowseRetap")
        recordObservation("FILES_PICKER_FOCUSED_V1 post-browse-screenshot=\(captured)")
        for label in ["Locations", "On My iPhone", "On My iPhone is Empty", "Recents", "Shared"] {
          let count = min(pickerMatches([label], in: fixture).count, 9)
          recordObservation("FILES_PICKER_FOCUSED_V1 post-browse-label=\(label) count=\(count)")
        }
      }
      guard reachedLocations,
        locationsAfterNavigation.count == 1,
        stockLocal.count == 1, pickerMatches(["On My iPhone is Empty"], in: fixture).count == 0
      else {
        throw PickerObservationError.locationsUnverified
      }
      _ = try verifiedPickerCancel(in: fixture)
      recordObservation("FILES_PICKER_V1 locations-proved-after-local-navigation")
      _ = captureFilesIfForeground(fixture, named: "FilesPickerLocations")
      let providerRow = try visibleFixtureRow(Self.enablementLabels, in: fixture)
      _ = try verifiedPickerCancel(in: fixture)
      guard fixture.state == .runningForeground, locationsAfterNavigation.count == 1,
        providerRow.isHittable, providerRow.isEnabled
      else { throw PickerObservationError.rootUnverified }
      providerRow.tap()
      recordObservation("FILES_PICKER_V1 fixture-location-tap-returned")
      guard captureLocalEvidence else { return nil }
      do {
        let fresh = try waitForFocusedPickerCancel(in: fixture, timeout: 8)
        recordObservation("FILES_PICKER_FOCUSED_V1 post-provider-ready=unique-enabled-hittable")
        return fresh
      } catch {
        let captured = captureFilesIfForeground(
          fixture, named: "FilesPickerAfterProviderTapFailure")
        recordObservation("FILES_PICKER_FOCUSED_V1 post-provider-screenshot=\(captured)")
        recordPickerAfterProviderFailure(in: fixture)
        throw error
      }
    }

    @MainActor
    private func recordPickerAfterProviderFailure(in fixture: XCUIApplication) {
      let cancel = fixture.navigationBars.buttons.matching(identifier: "Cancel")
      let root = fixture.navigationBars.matching(
        NSPredicate(
          format: "label IN %@ OR identifier IN %@", Self.enablementLabels, Self.enablementLabels))
      let locations = pickerMatches(["Locations"], in: fixture)
      recordObservation(
        "FILES_PICKER_FOCUSED_V1 post-provider-failure foreground=\(fixture.state == .runningForeground) cancel-count=\(min(cancel.count, 9)) cancel-enabled=\(cancel.count == 1 && cancel.firstMatch.isEnabled) cancel-hittable=\(cancel.count == 1 && cancel.firstMatch.isHittable) provider-root-count=\(min(root.count, 9)) locations-count=\(min(locations.count, 9))"
      )
    }

    @MainActor
    private func tapBrowseFromExactPickerLocalPage(in fixture: XCUIApplication) throws {
      // On iOS 27, tapping the selected Browse tab again can reveal Browse when
      // the picker is inside a location. Require the exact unchanged local page
      // and its selected tab before this single synthetic-fixture recovery tap.
      let cancel = try verifiedPickerCancel(in: fixture)
      let localTitle = pickerHeaderTitle(["On My iPhone"], in: fixture, cancel: cancel)
      let localEmpty = pickerMatches(["On My iPhone is Empty"], in: fixture)
      let locations = pickerMatches(["Locations"], in: fixture)
      let browse = fixture.tabBars.buttons.matching(identifier: "Browse")
      let appFrame = fixture.frame
      let browseFrame = browse.count == 1 ? browse.firstMatch.frame : .zero
      let geometryValid =
        !appFrame.isEmpty && !browseFrame.isEmpty
        && appFrame.contains(browseFrame)
        && browseFrame.width >= 44 && browseFrame.height >= 44
        && browseFrame.midY > appFrame.midY
        && browseFrame.maxY >= appFrame.minY + appFrame.height * 0.85
        && browseFrame.midY > cancel.frame.maxY
      guard fixture.state == .runningForeground, localTitle,
        localEmpty.count == 1, localEmpty.firstMatch.isHittable,
        locations.count == 0, browse.count == 1,
        browse.firstMatch.isSelected, browse.firstMatch.isEnabled, browse.firstMatch.isHittable,
        geometryValid
      else {
        recordObservation("FILES_PICKER_FOCUSED_V1 browse-retap=exact-local-state-unverified")
        throw PickerObservationError.locationsUnverified
      }

      // Recheck the exact guards immediately before the sole action.
      let freshCancel = try verifiedPickerCancel(in: fixture)
      let freshBrowseFrame = browse.firstMatch.frame
      guard fixture.state == .runningForeground,
        pickerHeaderTitle(["On My iPhone"], in: fixture, cancel: freshCancel),
        localEmpty.count == 1, localEmpty.firstMatch.isHittable,
        locations.count == 0, browse.count == 1,
        browse.firstMatch.isSelected, browse.firstMatch.isEnabled, browse.firstMatch.isHittable,
        appFrame.contains(freshBrowseFrame), freshBrowseFrame.width >= 44,
        freshBrowseFrame.height >= 44, freshBrowseFrame.midY > freshCancel.frame.maxY
      else {
        recordObservation("FILES_PICKER_FOCUSED_V1 browse-retap=pre-action-recheck-failed")
        throw PickerObservationError.locationsUnverified
      }
      recordObservation("FILES_PICKER_FOCUSED_V1 browse-retap=verified-selected-tab")
      browse.firstMatch.tap()
    }

    @MainActor
    private func tapVerifiedPickerBack(in fixture: XCUIApplication) throws {
      let names = ["Back", "Browse", "Locations"]
      let exactLabels = NSPredicate(format: "label IN %@ OR identifier IN %@", names, names)
      let headerButtons = fixture.navigationBars.buttons.matching(exactLabels)
      let matchCount = headerButtons.count
      guard matchCount <= 1 else { throw PickerObservationError.rootUnverified }

      let appFrame = fixture.frame
      let currentCancel = try verifiedPickerCancel(in: fixture)
      let cancelFrame = currentCancel.frame
      guard !appFrame.isEmpty, !cancelFrame.isEmpty,
        appFrame.contains(CGPoint(x: cancelFrame.midX, y: cancelFrame.midY)),
        cancelFrame.midX >= appFrame.midX, cancelFrame.midY <= appFrame.midY
      else { throw PickerObservationError.rootUnverified }
      let topLeft = CGRect(
        x: appFrame.minX + appFrame.width * 0.03, y: cancelFrame.midY - 18,
        width: appFrame.width * 0.17, height: 36)
      guard !topLeft.isEmpty, appFrame.contains(topLeft) else {
        throw PickerObservationError.rootUnverified
      }

      if matchCount == 1 {
        let back = headerButtons.firstMatch
        let frame = back.frame
        guard names.contains(back.label) || names.contains(back.identifier),
          !frame.isEmpty, topLeft.contains(CGPoint(x: frame.midX, y: frame.midY)),
          back.isEnabled, back.isHittable, fixture.state == .runningForeground
        else {
          recordObservation("FILES_PICKER_V1 local-back=exact-selector-unverified")
          throw PickerObservationError.rootUnverified
        }
        _ = try verifiedPickerCancel(in: fixture)
        guard fixture.state == .runningForeground, headerButtons.count == 1,
          names.contains(back.label) || names.contains(back.identifier),
          back.isEnabled, back.isHittable
        else { throw PickerObservationError.rootUnverified }
        recordObservation("FILES_PICKER_V1 local-back=exact-accessibility")
        back.tap()
        return
      }

      // The compact coordinate fallback is allowed only after fresh local-root proof.
      let freshCancel = try verifiedPickerCancel(in: fixture)
      let localEmpty = pickerMatches(["On My iPhone is Empty"], in: fixture)
      let localTitle = pickerHeaderTitle(["On My iPhone"], in: fixture, cancel: freshCancel)
      let browse = fixture.tabBars.buttons.matching(identifier: "Browse")
      let locations = pickerMatches(["Locations"], in: fixture)
      guard fixture.state == .runningForeground, localTitle,
        localEmpty.count == 1, localEmpty.firstMatch.isHittable,
        browse.count == 1, browse.firstMatch.isSelected, browse.firstMatch.isHittable,
        locations.count == 0
      else {
        recordObservation("FILES_PICKER_V1 local-back=geometry-unverified")
        throw PickerObservationError.rootUnverified
      }

      // Preserve the observed compact portrait geometry only with that exact local state.
      let frame = fixture.frame
      let freshCancelFrame = freshCancel.frame
      let cancelX = (freshCancelFrame.midX - frame.minX) / frame.width
      let cancelY = (freshCancelFrame.midY - frame.minY) / frame.height
      guard (320...430).contains(frame.width),
        (560...950).contains(frame.height), frame.width < frame.height,
        frame.contains(topLeft),
        (0.65...0.88).contains(cancelX), (0.08...0.18).contains(cancelY),
        (22...72).contains(freshCancelFrame.width),
        (22...72).contains(freshCancelFrame.height),
        freshCancel.isEnabled, freshCancel.isHittable, fixture.state == .runningForeground
      else {
        recordObservation("FILES_PICKER_V1 local-back=unverified")
        throw PickerObservationError.rootUnverified
      }
      recordObservation("FILES_PICKER_V1 local-back=bounded-geometry")
      fixture.coordinate(withNormalizedOffset: CGVector(dx: 0.10, dy: cancelY)).tap()
    }

    @MainActor
    private func verifiedPickerCancel(in fixture: XCUIApplication) throws -> XCUIElement {
      guard fixture.state == .runningForeground else {
        throw PickerObservationError.rootUnverified
      }
      let cancel = try pickerCancel(in: fixture, timeout: 0)
      let frame = fixture.frame
      let cancelFrame = cancel.frame
      guard !frame.isEmpty, !cancelFrame.isEmpty,
        frame.contains(CGPoint(x: cancelFrame.midX, y: cancelFrame.midY)),
        cancel.isEnabled, cancel.isHittable
      else { throw PickerObservationError.rootUnverified }
      return cancel
    }

    @MainActor
    private func pickerHeaderTitle(
      _ labels: [String], in fixture: XCUIApplication, cancel: XCUIElement
    ) -> Bool {
      let title = pickerMatches(labels, in: fixture)
      guard title.count == 1 else { return false }
      let heading = title.firstMatch.frame
      let cancelFrame = cancel.frame
      return !heading.isEmpty && heading.maxX < cancelFrame.midX
        && abs(heading.midY - cancelFrame.midY) <= cancelFrame.height / 2
    }

    @MainActor
    private func provePickerRoot(
      in fixture: XCUIApplication, allowExactHeaderTitle: Bool = false,
      currentCancel: XCUIElement? = nil
    ) throws {
      let cancel: XCUIElement
      if let currentCancel {
        cancel = currentCancel
      } else {
        cancel = try pickerCancel(in: fixture, timeout: 0)
      }
      let names = Self.enablementLabels
      let title = fixture.navigationBars.matching(
        NSPredicate(format: "label IN %@ OR identifier IN %@", names, names))
      let namedBar = title.firstMatch.waitForExistence(timeout: 5) && title.count == 1
      let namedHeader =
        allowExactHeaderTitle && title.count == 0
        && pickerHeaderTitle(names, in: fixture, cancel: cancel)
      guard namedBar || namedHeader, pickerMatches(["Locations"], in: fixture).count == 0
      else { throw PickerObservationError.rootUnverified }
    }

    @MainActor
    private func pickerCancel(in fixture: XCUIApplication, timeout: TimeInterval) throws
      -> XCUIElement
    {
      let query = fixture.navigationBars.buttons.matching(identifier: "Cancel")
      let cancel = try unique(query, timeout: timeout)
      guard fixture.state == .runningForeground, cancel.isHittable, cancel.isEnabled else {
        throw PickerObservationError.sheetUnverified
      }
      return cancel
    }

    @MainActor
    private func waitForFocusedPickerCancel(in fixture: XCUIApplication, timeout: TimeInterval)
      throws
      -> XCUIElement
    {
      let query = fixture.navigationBars.buttons.matching(identifier: "Cancel")
      let started = Date()
      let deadline = Date().addingTimeInterval(timeout)
      var nextCheckpoint = started.addingTimeInterval(5)
      while true {
        guard fixture.state == .runningForeground else {
          throw PickerObservationError.sheetUnverified
        }
        let count = query.count
        guard count <= 1 else { throw FixtureTestError.nonUniqueControl(count) }
        if count == 1 {
          let cancel = query.firstMatch
          let visible = cancel.isHittable
          let enabled = cancel.isEnabled
          if visible && enabled {
            recordObservation(
              "FILES_PICKER_FOCUSED_V1 picker-ready elapsed-seconds=\(Int(Date().timeIntervalSince(started))) cancel-count=1 cancel-visible=true cancel-enabled=true"
            )
            return cancel
          }
        }
        if timeout == 0 || Date() >= deadline { break }
        let now = Date()
        if now >= nextCheckpoint {
          let bars = fixture.navigationBars.count
          let sheets = fixture.sheets.count
          let visible = count == 1 && query.firstMatch.isHittable
          recordObservation(
            "FILES_PICKER_FOCUSED_V1 readiness-checkpoint elapsed-seconds=\(Int(now.timeIntervalSince(started))) foreground=true navigation-bars=\(min(bars, 9)) sheets=\(min(sheets, 9)) cancel-count=\(count) cancel-visible=\(visible)"
          )
          nextCheckpoint = now.addingTimeInterval(5)
        }
        RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.7)))
      }
      throw PickerObservationError.sheetUnverified
    }

    @MainActor
    private func dismissFocusedObservedPicker(in fixture: XCUIApplication, timeout: TimeInterval)
      -> Bool
    {
      guard fixture.state == .runningForeground,
        let cancel = try? waitForFocusedPickerCancel(in: fixture, timeout: timeout)
      else { return false }
      cancel.tap()
      let dismissed = fixture.buttons["fixture-opt-in-open-picker"].waitForExistence(timeout: 8)
      recordObservation("FILES_PICKER_FOCUSED_V1 delayed-picker-dismissal-visible=\(dismissed)")
      return dismissed
    }

    @MainActor
    private func dismissObservedPicker(in fixture: XCUIApplication) -> Bool {
      guard let cancel = try? pickerCancel(in: fixture, timeout: 0) else { return false }
      cancel.tap()
      return fixture.buttons["fixture-opt-in-open-picker"].waitForExistence(timeout: 5)
    }

    private static let enablementLabels = ["FilesFixture", "Raiun Files Rehearsal"]

    @MainActor
    private func finalDomainState(in fixture: XCUIApplication) -> String {
      guard fixture.state == .runningForeground else { return "unverified" }
      let receipt = fixture.staticTexts.matching(identifier: "fixture-opt-in-final-domain-receipt")
      guard receipt.count == 1 else { return "unverified" }
      let value = receipt.firstMatch.label
      return [
        "enabled", "disabled", "absent", "name-mismatch", "ambiguous", "query-failed", "timeout",
      ]
      .contains(value) ? value : "unverified"
    }

    @MainActor
    private func readEnablement(_ fixture: XCUIApplication, stage: String) -> Bool? {
      fixture.activate()
      let receipt = fixture.staticTexts["fixture-opt-in-domain-receipt"]
      let button = fixture.buttons["fixture-opt-in-read-domain"]
      var observed: Bool?
      defer {
        let value = observed.map { $0 ? "enabled" : "disabled" } ?? "unverified"
        recordObservation("FILES_ENABLEMENT_V1 stage=\(stage) domain=\(value)")
      }
      let prior = receipt.exists ? (receipt.value as? String).flatMap { Int($0) } : 0
      guard let prior, (0..<10).contains(prior),
        button.waitForExistence(timeout: 4), button.isHittable, button.isEnabled
      else { return nil }
      button.tap()
      // A fresh sequence distinguishes a new read from a stale label with the same state.
      let refreshed = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "exists == true AND value == %@", String(prior + 1)),
        object: receipt)
      guard XCTWaiter.wait(for: [refreshed], timeout: 8) == .completed else { return nil }
      switch receipt.label {
      case "domain-present enabled=true expectedName=true": observed = true
      case "domain-present enabled=false expectedName=true": observed = false
      default: break
      }
      return observed
    }

    @MainActor
    private func enablementDoneButton(in files: XCUIApplication) throws -> XCUIElement {
      let done = try unique(files.buttons.matching(identifier: "Done"), timeout: 4)
      let locations = files.staticTexts.matching(NSPredicate(format: "label == %@", "Locations"))
      guard files.state == .runningForeground, done.isHittable, done.isEnabled,
        locations.count == 1
      else { throw EnablementError.editStateUnverified }
      return done
    }

    @MainActor
    private func enableExactFixtureSwitch(in files: XCUIApplication) throws {
      let initial = try exactFixtureSwitch(in: files)
      switch initial.toggle.value as? String {
      case "1" where initial.hasExactRow:
        recordObservation("FILES_ENABLEMENT_V1 initial-switch=on")
        initial.toggle.tap()
        let off = XCTNSPredicateExpectation(
          predicate: NSPredicate(format: "value == %@", "0"), object: initial.toggle)
        guard XCTWaiter.wait(for: [off], timeout: 5) == .completed else {
          throw EnablementError.switchDidNotTurnOff
        }
      case "0":
        recordObservation("FILES_ENABLEMENT_V1 initial-switch=off")
      default:
        recordObservation("FILES_ENABLEMENT_V1 action=initial-switch-unverified")
        throw EnablementError.switchNotOff
      }

      // Re-resolve the exact fixture control after the optional baseline transition.
      _ = try enablementDoneButton(in: files)
      let measured = try exactFixtureSwitch(in: files)
      guard measured.toggle.value as? String == "0",
        !initial.hasExactRow || measured.hasExactRow
      else { throw EnablementError.switchNotOff }
      recordObservation("FILES_ENABLEMENT_V1 baseline-switch-off=true")
      let toggle = measured.toggle
      toggle.tap()
      recordObservation("FILES_ENABLEMENT_V1 action=exact-switch-tap-returned")
      let on = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "value == %@", "1"), object: toggle)
      guard XCTWaiter.wait(for: [on], timeout: 5) == .completed else {
        throw EnablementError.switchDidNotTurnOn
      }
      recordObservation("FILES_ENABLEMENT_V1 switch-on=true")
    }

    @MainActor
    private func exactFixtureSwitch(in files: XCUIApplication) throws
      -> (toggle: XCUIElement, hasExactRow: Bool)
    {
      let names = Self.enablementLabels
      let exact = NSPredicate(format: "label IN %@ OR identifier IN %@", names, names)
      let rowID = NSPredicate(format: "identifier == %@", "DOC.sidebar.item.FilesFixture")
      let namedRows = files.cells.matching(
        NSCompoundPredicate(orPredicateWithSubpredicates: [
          exact, rowID,
        ]))
      let rows: XCUIElementQuery
      if namedRows.count == 0 {
        let bundleRows = files.cells.containing(.staticText, identifier: names[0])
        let domainRows = files.cells.containing(.staticText, identifier: names[1])
        let bundleCount = bundleRows.count
        guard bundleCount == 0 || domainRows.count == 0 else {
          recordObservation("FILES_ENABLEMENT_V1 action=ambiguous-row")
          throw EnablementError.switchMissingOrAmbiguous
        }
        rows = bundleCount == 0 ? domainRows : bundleRows
      } else {
        rows = namedRows
      }
      let rowCount = rows.count
      guard rowCount <= 1 else {
        recordObservation("FILES_ENABLEMENT_V1 action=ambiguous-row")
        throw EnablementError.switchMissingOrAmbiguous
      }

      let directSwitches = files.switches.matching(exact)
      let switches = rowCount == 1 ? rows.firstMatch.switches : directSwitches
      let count = switches.count
      let directCount = directSwitches.count
      recordObservation(
        "FILES_ENABLEMENT_V1 switch-candidates=\(min(count, 9)) exact-labelled=\(min(directCount, 9))"
      )
      // If both routes resolve a switch, verify they identify the same accessible control.
      let toggle = switches.firstMatch
      guard count == 1, directCount <= 1, toggle.isHittable, toggle.isEnabled,
        rowCount == 0 || directCount == 0
          || (toggle.frame == directSwitches.firstMatch.frame
            && toggle.identifier == directSwitches.firstMatch.identifier)
      else { throw EnablementError.switchMissingOrAmbiguous }
      return (toggle: toggle, hasExactRow: rowCount == 1)
    }
  #endif

  @MainActor
  private func visibleFixtureRow(
    _ labels: [String], in files: XCUIApplication, timeout: TimeInterval = 8
  ) throws -> XCUIElement {
    let exact = NSPredicate(format: "label IN %@ OR identifier IN %@", labels, labels)
    let primary = files.descendants(matching: .any).matching(exact)
    guard primary.firstMatch.waitForExistence(timeout: timeout), files.state == .runningForeground
    else { throw FixtureTestError.nonUniqueControl(0) }
    for type: XCUIElement.ElementType in [.button, .cell, .staticText, .other] {
      let candidates = files.descendants(matching: type).matching(exact)
      let matches = candidates.count
      guard matches <= 8 else { throw FixtureTestError.nonUniqueControl(matches) }
      let visible = candidates.allElementsBoundByIndex.filter { $0.isHittable && $0.isEnabled }
      if visible.count == 1 { return visible[0] }
      if visible.count > 1 { throw FixtureTestError.nonUniqueControl(visible.count) }
    }
    throw FixtureTestError.nonUniqueControl(0)
  }

  @MainActor
  private func recordPostEditState(_ files: XCUIApplication) {
    // Only fixed synthetic/stock labels; never dump the Files hierarchy.
    let probes: [(String, XCUIElement.ElementType, String)] = [
      ("fixtureSwitch", .switch, "Raiun Files Rehearsal"),
      ("doneButton", .button, "Done"),
      ("locationsHeader", .staticText, "Locations"),
    ]
    for (name, type, label) in probes {
      // Emit separately so a later AX timeout does not lose earlier results.
      let count = files.descendants(matching: type)
        .matching(NSPredicate(format: "label == %@ OR identifier == %@", label, label)).count
      recordObservation("FILES_POST_EDIT_AX_V1 probe=\(name) count=\(min(count, 9))")
    }
  }

  @MainActor
  private func registeredDomainReceipt(_ fixture: XCUIApplication) -> String? {
    fixture.activate()
    let inspect = fixture.buttons["fixture-opt-in-read-domain"]
    guard inspect.waitForExistence(timeout: 4) else { return nil }
    inspect.tap()
    let receipt = fixture.staticTexts["fixture-opt-in-domain-receipt"]
    guard receipt.waitForExistence(timeout: 4) else { return nil }
    let label = receipt.label
    let pattern = #"^domain-present enabled=(true|false) expectedName=(true|false)$"#
    guard label.range(of: pattern, options: .regularExpression) != nil else {
      if ["domain-absent", "domain-query-failed"].contains(label) {
        recordObservation("FILES_POST_EDIT_DOMAIN_V1 \(label)")
      }
      return nil
    }
    recordObservation("FILES_POST_EDIT_DOMAIN_V1 \(label)")
    return label
  }

  private func recordObservation(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
  }

  private static let rootMore = NSPredicate(
    format: "label IN %@ OR identifier == %@", ["More", "More Options"], "TopOverflowBarButtonItem")

  @MainActor
  private func locationsRootMore(in files: XCUIApplication, browse: XCUIElement) throws
    -> XCUIElement
  {
    guard files.state == .runningForeground,
      proveBrowseRoot(files, browse: browse, stage: "before-root-more")
    else { throw FixtureTestError.unprovenBrowseLocationsRoot }

    let exact = files.buttons.matching(Self.rootMore)
    _ = exact.firstMatch.waitForExistence(timeout: 4)
    let total = exact.count
    let scanned = total <= 8
    let visible = scanned ? exact.allElementsBoundByIndex.filter { $0.isHittable } : []
    let types: [(String, XCUIElement.ElementType)] = [
      ("menuItem", .menuItem), ("cell", .cell), ("staticText", .staticText),
    ]
    var fields = [
      "button.exact=\(min(total, 9))",
      "button.hittable=\(scanned ? String(visible.count) : "unscanned")",
    ]
    for (name, type) in types {
      let count = files.descendants(matching: type).matching(Self.rootMore).count
      fields.append("\(name).exact=\(min(count, 9))")
    }
    print("FILES_LOCATIONS_MORE_AX_V1 \(fields.joined(separator: " "))")
    guard visible.count == 1, visible[0].isEnabled,
      files.state == .runningForeground, browse.isSelected
    else { throw FixtureTestError.unresolvedLocationsMore }
    return visible[0]
  }

  @MainActor
  private func reachBrowseLocationsRoot(
    in files: XCUIApplication, browse: XCUIElement
  ) throws {
    if proveBrowseRoot(files, browse: browse, stage: "initial") { return }

    // Apple documents tapping Browse again when its Browse screen is absent.
    // https://support.apple.com/en-ie/guide/iphone/iphe4bff8827/27/ios/27
    guard files.state == .runningForeground, browse.isSelected else {
      throw FixtureTestError.unprovenBrowseLocationsRoot
    }
    let selectedBrowse = files.tabBars.buttons.matching(
      NSPredicate(format: "label == %@", "Browse"))
    let matches = selectedBrowse.count
    print("FILES_BROWSE_RECOVERY_V1 selectedBrowseMatches=\(matches)")
    guard matches == 1, selectedBrowse.firstMatch.isSelected,
      selectedBrowse.firstMatch.isEnabled, selectedBrowse.firstMatch.isHittable
    else { throw FixtureTestError.unprovenBrowseLocationsRoot }
    selectedBrowse.firstMatch.tap()
    guard proveBrowseRoot(files, browse: selectedBrowse.firstMatch, stage: "browse-tab-retap")
    else {
      throw FixtureTestError.unprovenBrowseLocationsRoot
    }
  }

  @MainActor
  private func proveBrowseRoot(
    _ files: XCUIApplication, browse: XCUIElement, stage: String
  ) -> Bool {
    let locations = files.staticTexts.matching(NSPredicate(format: "label == %@", "Locations"))
    _ = locations.firstMatch.waitForExistence(timeout: 4)
    let selected = browse.isSelected
    let header = locations.count
    let navigation = files.navigationBars.matching(identifier: "Browse").count
    // The stock row independently corroborates the Locations view on a compact screen.
    let localRow = stockLocalRows(in: files)
    let proved = selected && header == 1 && (navigation == 1 || localRow)
    print(
      "FILES_BROWSE_ROOT_V1 stage=\(stage) browseSelected=\(selected) locations=\(header) "
        + "browseNav=\(navigation) stockLocalRow=\(localRow) proved=\(proved)"
    )
    return proved
  }

  @MainActor
  private func stockLocalRows(in files: XCUIApplication) -> Bool {
    let name = "On My iPhone"
    let buttons = files.buttons.matching(NSPredicate(format: "label == %@", name))
    let cells = files.cells.containing(.staticText, identifier: name)
    let buttonCount = buttons.count
    let cellCount = cells.count
    return buttonCount <= 1 && cellCount <= 1 && (buttonCount == 1 || cellCount == 1)
  }

  @MainActor
  func testObserveFilesOverflow() throws {
    continueAfterFailure = false
    executionTimeAllowance = 240
    let fixture = XCUIApplication()
    fixture.launchArguments = [
      "--raiun-files-fixture-ui-enable", "83efc813-88af-412c-be90-798e0bcb8109",
    ]
    fixture.launch()
    let status = fixture.staticTexts["fixture-opt-in-status"]
    let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
    var overflowAttempted = false
    var screenshotCaptured = false
    var cleanupAttempted = false
    defer {
      if overflowAttempted && !screenshotCaptured {
        _ = captureOverflowIfForeground(files)
      }
      if !cleanupAttempted {
        _ = cancelObservation(fixture, status: status)
      }
    }
    guard waitForLabel("waiting-for-files-opt-in", on: status, timeout: 15) else {
      throw FixtureTestError.fixtureNotRegistered
    }

    files.activate()
    let browse = try unique(files.tabBars.buttons.matching(identifier: "Browse"), timeout: 8)
    browse.tap()
    let rootBeforeTap =
      browse.isSelected
      && files.navigationBars.matching(identifier: "Browse").count == 1
    let overflow = try unique(
      files.navigationBars.buttons.matching(
        NSPredicate(
          format: "identifier == %@", "TopOverflowBarButtonItem")), timeout: 5)
    overflowAttempted = true
    overflow.tap()
    screenshotCaptured = captureOverflowIfForeground(files)
    if screenshotCaptured {
      recordOverflowState(files, rootBeforeTap: rootBeforeTap, browse: browse)
    }

    cleanupAttempted = true
    let domainAbsent = cancelObservation(fixture, status: status)
    XCTAssertTrue(
      screenshotCaptured, "Files did not remain foreground for the overflow screenshot.")
    XCTAssertTrue(domainAbsent, "The exact fixture domain absence was not observed.")
  }

  @MainActor
  private func captureOverflowIfForeground(_ files: XCUIApplication) -> Bool {
    captureFilesIfForeground(files, named: "FilesOverflowAfterPublicTap")
  }

  @MainActor
  private func captureFilesIfForeground(_ files: XCUIApplication, named name: String) -> Bool {
    guard files.state == .runningForeground else { return false }
    let attachment = XCTAttachment(
      data: files.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
    attachment.name = name
    attachment.lifetime = .keepAlways
    XCTContext.runActivity(named: "Capture foreground Files state") { activity in
      activity.add(attachment)
    }
    if name == "FilesOverflowAfterPublicTap" {
      print("FILES_OVERFLOW_SCREENSHOT_V1 captured")
    } else if name == "FilesLocationsRootBeforeMore" {
      print("FILES_LOCATIONS_MORE_SCREENSHOT_V1 before-more")
    } else if name == "FilesLocationsRootMoreFailure" {
      print("FILES_LOCATIONS_MORE_SCREENSHOT_V1 lookup-failure")
    } else if name == "FilesFixtureDocument" {
      print("FILES_DIRECT_PREVIEW_V1 screenshot-captured")
    } else if name.hasPrefix("FilesPicker") {
      print("FILES_PICKER_V1 screenshot-captured")
    } else {
      print("FILES_BROWSE_ROOT_SCREENSHOT_V1 captured")
    }
    return true
  }

  @MainActor
  private func recordOverflowState(
    _ files: XCUIApplication, rootBeforeTap: Bool, browse: XCUIElement
  ) {
    let types: [(String, XCUIElement.ElementType)] = [
      ("menuItem", .menuItem), ("button", .button), ("cell", .cell), ("staticText", .staticText),
    ]
    var receipt = [
      "browseRootBeforeTap=\(rootBeforeTap)", "browseSelectedAfterTap=\(browse.isSelected)",
      "browseNavAfterTap=\(files.navigationBars.matching(identifier: "Browse").count)",
      "locationsExactAfterTap=\(files.staticTexts.matching(NSPredicate(format: "label == %@", "Locations")).count)",
    ]
    for (name, type) in types {
      let exact = files.descendants(matching: type).matching(Self.editLabel)
      receipt.append("\(name).exactEdit=\(exact.count)")
    }
    print("FILES_OVERFLOW_OBSERVATION_V1 \(receipt.joined(separator: " "))")
  }

  @MainActor
  private func cancelObservation(
    _ fixture: XCUIApplication, status: XCUIElement, probeMetadata: Bool = false,
    includeSentinel: Bool = false, finishDomainObservation: Bool = false,
    requireHittableCancel: Bool = false
  ) -> Bool {
    guard fixtureIsRunning(fixture) else {
      if includeSentinel { print("FILES_METADATA_ROUND_TRIP_V2 unverified") }
      print("FILES_OVERFLOW_CLEANUP_V1 unverified")
      return false
    }
    fixture.activate()
    let metadata = fixture.buttons["fixture-post-failure-metadata"]
    let probing = probeMetadata && metadata.exists && metadata.isEnabled
    let finish = fixture.buttons["fixture-opt-in-finish-files"]
    let cancel: XCUIElement
    if probing {
      cancel = metadata
    } else if finishDomainObservation && finish.exists && finish.isEnabled {
      cancel = finish
    } else {
      cancel = fixture.buttons["fixture-opt-in-cancel"]
    }
    if requireHittableCancel {
      guard fixture.state == .runningForeground, !probing, !finishDomainObservation,
        fixture.buttons.matching(identifier: "fixture-opt-in-cancel").count == 1,
        cancel.isEnabled, cancel.isHittable
      else {
        print("FILES_OVERFLOW_CLEANUP_V1 unverified")
        return false
      }
    }
    if cancel.exists && cancel.isEnabled { cancel.tap() }
    let receipt = fixture.staticTexts["fixture-post-failure-metadata-receipt"]
    if probing && includeSentinel {
      // Six three-second callbacks fit inside this observation window.
      _ = receipt.waitForExistence(timeout: 20)
    }
    let absent = waitForLabel(
      "request-failed-domain-absent", on: status, timeout: probing && !includeSentinel ? 35 : 20)
    if includeSentinel {
      let label = receipt.exists ? receipt.label : "unverified"
      let step =
        #"(?:exact|reverse-mismatch|(?:forward|reverse)-(?:missing|timeout|(?:NSFileProviderErrorDomain|NSCocoaErrorDomain|NSPOSIXErrorDomain|other):-?[0-9]+))"#
      let pattern = "\\A(?:manager-unavailable|root=\(step) folder=\(step) sentinel=\(step))\\z"
      let verified = label.range(of: pattern, options: .regularExpression) != nil
      print("FILES_METADATA_ROUND_TRIP_V2 \(verified ? label : "unverified")")
    } else if probeMetadata {
      let label = receipt.exists ? receipt.label : "unverified"
      let pattern = #"^(unverified|manager-unavailable|root=[A-Za-z0-9:-]+ folder=[A-Za-z0-9:-]+)$"#
      print(
        "FILES_METADATA_ROUND_TRIP_V1 \(label.range(of: pattern, options: .regularExpression) != nil ? label : "unverified")"
      )
    }
    print("FILES_OVERFLOW_CLEANUP_V1 \(absent ? "exact-domain-absent" : "unverified")")
    return absent
  }

  private static let editLabels = ["Edit", "Edit Locations", "Edit Sidebar"]
  private static let editLabel = NSPredicate(format: "label IN %@", editLabels)

  @MainActor
  private func selectLocationsEdit(
    in files: XCUIApplication, priorEditButtons: Int
  ) throws -> XCUIElement {
    let items = files.descendants(matching: .menuItem).matching(Self.editLabel)
    _ = items.firstMatch.waitForExistence(timeout: 4)
    let menuItems = items.count
    if menuItems == 1, items.firstMatch.isHittable {
      return items.firstMatch
    }
    if menuItems > 1 {
      recordMenuEvidence(
        in: files, reason: "ambiguous-menu-items", priorEditButtons: priorEditButtons)
      throw FixtureTestError.unresolvedLocationsEdit
    }

    let panelTypes: [XCUIElement.ElementType] = [.menu, .popover, .sheet]
    let panelQueries = panelTypes.map { files.descendants(matching: $0) }
    let panelCount = panelQueries.map(\.count).reduce(0, +)
    guard panelCount <= 4 else {
      recordMenuEvidence(in: files, reason: "too-many-panels", priorEditButtons: priorEditButtons)
      throw FixtureTestError.unresolvedLocationsEdit
    }
    let panels = panelQueries.flatMap { $0.allElementsBoundByIndex }.filter { $0.isHittable }
    if panels.count == 1 {
      let buttons = panels[0].buttons.matching(Self.editLabel)
      let cells = panels[0].cells.matching(Self.editLabel)
      if buttons.count == 1, cells.count == 0, buttons.firstMatch.isHittable {
        return buttons.firstMatch
      }
      if cells.count == 1, buttons.count == 0, cells.firstMatch.isHittable {
        return cells.firstMatch
      }
    } else if panels.isEmpty && menuItems == 0 && priorEditButtons == 0 {
      // Some system menus are flattened into buttons in the accessibility snapshot.
      let buttons = files.buttons.matching(Self.editLabel)
      if buttons.count == 1, buttons.firstMatch.isHittable {
        return buttons.firstMatch
      }
    }

    recordMenuEvidence(
      in: files, reason: "no-unique-exact-action", priorEditButtons: priorEditButtons)
    throw FixtureTestError.unresolvedLocationsEdit
  }

  @MainActor
  private func recordMenuEvidence(
    in files: XCUIApplication, reason: String, priorEditButtons: Int
  ) {
    let types: [(String, XCUIElement.ElementType)] = [
      ("menuItem", .menuItem), ("button", .button), ("cell", .cell), ("staticText", .staticText),
    ]
    var counts = ["reason=\(reason)", "priorExactEditButtons=\(priorEditButtons)"]
    for (name, type) in types {
      let exact = files.descendants(matching: type).matching(Self.editLabel)
      counts.append("\(name).exactEdit=\(exact.count)")
    }
    counts.append("allowedLabels=\(Self.editLabels.joined(separator: "|"))")
    let message = counts.joined(separator: "\n")
    print("FILES_FIXTURE_MENU_DIAGNOSTIC_V1 \(counts.joined(separator: " "))")
    XCTContext.runActivity(named: "Files overflow menu diagnostics") { activity in
      let attachment = XCTAttachment(string: message)
      attachment.name = "FilesOverflowMenuDiagnostics"
      attachment.lifetime = .keepAlways
      activity.add(attachment)
    }
  }

  @MainActor
  private func fixtureIsRunning(_ fixture: XCUIApplication) -> Bool {
    fixture.state == .runningForeground || fixture.state == .runningBackground
      || fixture.state == .runningBackgroundSuspended
  }

  @MainActor
  private func unique(_ query: XCUIElementQuery, timeout: TimeInterval) throws -> XCUIElement {
    let first = query.firstMatch
    let found = timeout > 0 ? first.waitForExistence(timeout: timeout) : first.exists
    guard found, query.count == 1 else {
      throw FixtureTestError.nonUniqueControl(query.count)
    }
    return first
  }

  @MainActor
  private func waitForLabel(_ label: String, on element: XCUIElement, timeout: TimeInterval)
    -> Bool
  {
    let expectation = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "label == %@", label), object: element)
    return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
  }

  @MainActor
  private func waitForTerminal(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
    let expectation = XCTNSPredicateExpectation(
      predicate: NSPredicate(
        format: "label IN %@",
        ["completed-and-removed", "request-failed-domain-absent", "cleanup-failed"]),
      object: element)
    return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
  }

  private enum FixtureTestError: Error {
    case nonUniqueControl(Int)
    case fixtureNotRegistered, unknownInitialSwitchState, fixtureSwitchDidNotEnable
    case fixtureProcessEnded, terminalReceiptMissing, unresolvedLocationsEdit,
      unprovenBrowseLocationsRoot
    case unresolvedLocationsMore
  }
}
