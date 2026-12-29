import Foundation
import UIKit
import WebKit
import XCTest

@testable import Raiun

@MainActor
final class OCNoteEditableBridgeTests: XCTestCase {
  private static let initialLoadWait = TimeInterval(
    OCNoteReadOnlyController.initialLoadTimeoutSeconds + 3)
  private static let note =
    #"{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Notes 📝"}]}]}"#

  func testExplicitEditQueuesFormattingAndSerializesOneSnapshotAtATime() async throws {
    let ready = expectation(description: "Editable note mounted")
    var status: OCNoteReadOnlyController.Status?
    let owner = makeOwner(
      editingAdmitted: { true },
      onStatus: { result in
        status = result
        ready.fulfill()
      })
    let (window, previousKey) = try mount(owner)
    defer {
      owner.revoke()
      unmount(window, previousKey: previousKey)
    }
    let mounted = await XCTWaiter().fulfillment(of: [ready], timeout: Self.initialLoadWait)
    guard mounted == .completed, status == .ready else {
      let attachment = XCTAttachment(
        string: """
          Mounted result: \(mounted)
          Bridge status: \(String(describing: status))
          \(mountedState(owner, window: window))
          """)
      attachment.name = "ocnote-edit-initial-window-synthetic"
      attachment.lifetime = .keepAlways
      add(attachment)
      XCTFail("The cold-start Notes bridge did not become ready.")
      return
    }

    let unchanged = expectation(description: "First snapshot preserves the source")
    XCTAssertTrue(
      owner.requestSnapshot { bytes in
        XCTAssertEqual(bytes, Data(Self.note.utf8))
        unchanged.fulfill()
      })
    XCTAssertFalse(owner.requestSnapshot { _ in XCTFail("Overlapping snapshot published") })
    XCTAssertFalse(owner.sendFormatting(.heading))
    let first = await XCTWaiter().fulfillment(of: [unchanged], timeout: 3)
    XCTAssertEqual(first, .completed)

    let queued = expectation(description: "Known formatting command queued")
    XCTAssertTrue(
      owner.sendFormatting(.heading) { success in
        XCTAssertTrue(success)
        queued.fulfill()
      })
    let formatted = await XCTWaiter().fulfillment(of: [queued], timeout: 3)
    XCTAssertEqual(formatted, .completed)

    let changed = expectation(description: "Second snapshot includes formatting")
    let beforeSnapshot = mountedState(owner, window: window)
    XCTAssertTrue(
      owner.requestSnapshot { bytes in
        guard let bytes, let text = String(data: bytes, encoding: .utf8) else {
          let attachment = XCTAttachment(
            string: """
              Before request: \(beforeSnapshot)
              At callback: \(self.mountedState(owner, window: window))
              """)
          attachment.name = "ocnote-edit-snapshot-window-synthetic"
          attachment.lifetime = .keepAlways
          self.add(attachment)
          XCTFail("Missing bounded UTF-8 snapshot")
          changed.fulfill()
          return
        }
        XCTAssertTrue(text.contains(#""type":"heading""#))
        XCTAssertTrue(text.contains("Notes 📝"))
        changed.fulfill()
      })
    let second = await XCTWaiter().fulfillment(of: [changed], timeout: 3)
    XCTAssertEqual(second, .completed)
  }

  func testAdmittedChangePullDoesNotBlockFormattingOrExplicitSnapshot() async throws {
    let ready = expectation(description: "Editor mounted")
    let owner = makeOwner(
      editingAdmitted: { true },
      onStatus: { status in
        XCTAssertEqual(status, .ready)
        ready.fulfill()
      })
    let (window, previousKey) = try mount(owner)
    defer {
      owner.revoke()
      unmount(window, previousKey: previousKey)
    }
    let mounted = await XCTWaiter().fulfillment(of: [ready], timeout: Self.initialLoadWait)
    XCTAssertEqual(mounted, .completed)
    let changed = expectation(description: "Received formatted change without snapshot")
    var checkpoint: Data?
    XCTAssertTrue(
      owner.observeChanges { bytes in
        checkpoint = bytes
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains(#""type":"heading""#))
        changed.fulfill()
      })
    XCTAssertFalse(owner.observeChanges { _ in XCTFail("Duplicate observer") })
    XCTAssertTrue(owner.sendFormatting(.heading))
    let received = await XCTWaiter().fulfillment(of: [changed], timeout: 3)
    XCTAssertEqual(received, .completed)
    let saved = expectation(description: "Explicit snapshot matches change")
    XCTAssertTrue(
      owner.requestSnapshot { bytes in
        XCTAssertNotNil(bytes)
        XCTAssertEqual(checkpoint, bytes)
        saved.fulfill()
      })
    let result = await XCTWaiter().fulfillment(of: [saved], timeout: 3)
    XCTAssertEqual(result, .completed)
  }

  func testOversizedChangeReportsFailureThenObservesUndo() async throws {
    let template =
      #"{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Title"}]},{"type":"heading","attrs":{"level":2,"id":"PADDING"},"content":[{"type":"text","text":"End"}]}]}"#
    let padding = String(
      repeating: "a", count: OCNoteImport.maximumBytes - template.utf8.count + "PADDING".count)
    let source = template.replacingOccurrences(of: "PADDING", with: padding)
    let expected = Data(source.utf8)
    XCTAssertEqual(expected.count, OCNoteImport.maximumBytes)

    let ready = expectation(description: "Maximum-sized note mounted")
    let owner = makeOwner(
      source: source, editingAdmitted: { true },
      onStatus: { status in
        XCTAssertEqual(status, .ready)
        ready.fulfill()
      })
    let (window, previousKey) = try mount(owner)
    defer {
      owner.revoke()
      unmount(window, previousKey: previousKey)
    }
    let mounted = await XCTWaiter().fulfillment(of: [ready], timeout: Self.initialLoadWait)
    guard mounted == .completed else {
      XCTFail("Maximum-sized note did not mount.")
      return
    }

    let failure = expectation(description: "Oversized edit provides no bytes and reports failure")
    let bounded = expectation(description: "Undo publishes the original bounded document")
    var reportedFailure = false
    XCTAssertTrue(
      owner.observeChanges(onFailure: {
        XCTAssertFalse(reportedFailure)
        reportedFailure = true
        failure.fulfill()
      }) { bytes in
        XCTAssertTrue(reportedFailure)
        XCTAssertEqual(bytes, expected)
        bounded.fulfill()
      })
    XCTAssertTrue(owner.sendFormatting(.heading))
    let oversized = await XCTWaiter().fulfillment(of: [failure], timeout: 3)
    XCTAssertEqual(oversized, .completed)

    XCTAssertTrue(owner.sendFormatting(.undo))
    let restored = await XCTWaiter().fulfillment(of: [bounded], timeout: 3)
    XCTAssertEqual(restored, .completed)
  }

  private func mountedState(_ owner: UIViewController, window: UIWindow) -> String {
    let view = owner.viewIfLoaded
    let webView = view?.subviews.compactMap { $0 as? WKWebView }.first
    return [
      "scene active=\(window.windowScene?.activationState == .foregroundActive)",
      "window key=\(window.isKeyWindow)",
      "window visible=\(!window.isHidden)",
      "host attached=\(view?.window === window)",
      "WebView attached=\(webView?.window === window)",
      "WebView visible=\(webView?.isHidden == false)",
      "nonempty WebView=\(webView?.bounds.isEmpty == false)",
    ].joined(separator: ", ")
  }

  func testReadOnlyDefaultNeverAcceptsEditOperations() async throws {
    let ready = expectation(description: "Read-only note mounted")
    let owner = makeOwner { status in
      XCTAssertEqual(status, .ready)
      ready.fulfill()
    }
    let (window, previousKey) = try mount(owner)
    defer {
      owner.revoke()
      unmount(window, previousKey: previousKey)
    }
    let mounted = await XCTWaiter().fulfillment(of: [ready], timeout: Self.initialLoadWait)
    XCTAssertEqual(mounted, .completed)
    XCTAssertFalse(owner.sendFormatting(.bold))
    XCTAssertFalse(owner.observeChanges { _ in XCTFail("Read-only note published a change") })
    XCTAssertFalse(owner.requestSnapshot { _ in XCTFail("Read-only note published bytes") })
  }

  func testRevokedEditingAdmissionSuppressesSnapshotAndPermanentlyRetires() async throws {
    let admission = OCNoteTestAdmission()
    let ready = expectation(description: "Editable note mounted")
    let owner = makeOwner(
      editingAdmitted: { admission.isCurrent },
      onStatus: { status in
        XCTAssertEqual(status, .ready)
        ready.fulfill()
      })
    let (window, previousKey) = try mount(owner)
    defer {
      owner.revoke()
      unmount(window, previousKey: previousKey)
    }
    let mounted = await XCTWaiter().fulfillment(of: [ready], timeout: Self.initialLoadWait)
    XCTAssertEqual(mounted, .completed)

    let late = expectation(description: "Revoked snapshot delivered")
    late.isInverted = true
    XCTAssertTrue(owner.observeChanges(onFailure: { late.fulfill() }) { _ in late.fulfill() })
    XCTAssertTrue(owner.requestSnapshot { _ in late.fulfill() })
    admission.isCurrent = false
    XCTAssertFalse(owner.recheckAdmission())
    admission.isCurrent = true
    XCTAssertFalse(owner.observeChanges { _ in late.fulfill() })
    XCTAssertFalse(owner.requestSnapshot { _ in late.fulfill() })
    XCTAssertTrue(owner.view.subviews.isEmpty)
    let discarded = await XCTWaiter().fulfillment(of: [late], timeout: 2.2)
    XCTAssertEqual(discarded, .completed)
  }

  func testContentProcessFailureAfterReadyReportsTerminalStatusOnce() async throws {
    let ready = expectation(description: "Editor ready")
    let failed = expectation(description: "Editor retired after process failure")
    var statuses: [OCNoteReadOnlyController.Status] = []
    let owner = makeOwner(
      editingAdmitted: { true },
      onStatus: { status in
        statuses.append(status)
        if status == .ready { ready.fulfill() }
        if status == .unavailable { failed.fulfill() }
      })
    let (window, previousKey) = try mount(owner)
    defer {
      owner.revoke()
      unmount(window, previousKey: previousKey)
    }
    let mounted = await XCTWaiter().fulfillment(of: [ready], timeout: Self.initialLoadWait)
    XCTAssertEqual(mounted, .completed)
    let page = try XCTUnwrap(owner.view.subviews.compactMap { $0 as? WKWebView }.first)
    XCTAssertTrue(owner.requestSnapshot { _ in XCTFail("Retired editor published a snapshot.") })
    owner.webViewWebContentProcessDidTerminate(page)
    owner.webViewWebContentProcessDidTerminate(page)
    let reported = await XCTWaiter().fulfillment(of: [failed], timeout: 3)
    XCTAssertEqual(reported, .completed)
    XCTAssertEqual(statuses, [.ready, .unavailable])
    XCTAssertTrue(owner.view.subviews.isEmpty)
    XCTAssertFalse(owner.requestSnapshot { _ in XCTFail("Retired editor published bytes.") })
  }

  private func makeOwner(
    source: String = OCNoteEditableBridgeTests.note,
    editingAdmitted: (@MainActor () -> Bool)? = nil,
    onStatus: @escaping @MainActor (OCNoteReadOnlyController.Status) -> Void
  ) -> OCNoteReadOnlyController {
    let presentation = OCNoteReadOnlyController.Presentation(
      label: "Synthetic note", imageLabel: "Offline image",
      foreground: 0x171717, background: 0xFFFFFF, dark: false)
    let document = Data(source.utf8)
    if let editingAdmitted {
      return OCNoteReadOnlyController(
        document: document, presentation: presentation, admitted: { true },
        editingAdmitted: editingAdmitted, onStatus: onStatus)
    }
    return OCNoteReadOnlyController(
      document: document, presentation: presentation, admitted: { true }, onStatus: onStatus)
  }

  private func mount(_ controller: OCNoteReadOnlyController) throws -> (UIWindow, UIWindow?) {
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        .first { $0.activationState == .foregroundActive })
    let previousKey = scene.windows.first { $0.isKeyWindow }
    let window = UIWindow(windowScene: scene)
    window.frame = scene.coordinateSpace.bounds
    window.rootViewController = controller
    // Formatting focuses the native WebKit editor, which needs a key window for keyboard input.
    window.makeKeyAndVisible()
    window.layoutIfNeeded()
    controller.view.layoutIfNeeded()
    XCTAssertEqual(scene.activationState, .foregroundActive)
    XCTAssertTrue(window.isKeyWindow)
    XCTAssertFalse(window.isHidden)
    XCTAssertTrue(window.rootViewController === controller)
    XCTAssertTrue(controller.view.window === window)
    XCTAssertGreaterThan(controller.view.bounds.width, 0)
    XCTAssertGreaterThan(controller.view.bounds.height, 0)
    XCTAssertEqual(controller.view.bounds.width, scene.coordinateSpace.bounds.width, accuracy: 0.5)
    XCTAssertEqual(
      controller.view.bounds.height, scene.coordinateSpace.bounds.height, accuracy: 0.5)
    return (window, previousKey)
  }

  private func unmount(_ window: UIWindow, previousKey: UIWindow?) {
    window.isHidden = true
    window.rootViewController = nil
    previousKey?.makeKey()
  }
}

@MainActor
final class OCNoteTestAdmission {
  var isCurrent = true
}
