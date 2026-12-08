import Foundation
import UIKit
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
    let window = try mount(owner)
    defer {
      owner.revoke()
      window.isHidden = true
    }
    let mounted = await XCTWaiter().fulfillment(of: [ready], timeout: Self.initialLoadWait)
    guard mounted == .completed, status == .ready else {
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
    XCTAssertTrue(
      owner.requestSnapshot { bytes in
        guard let bytes, let text = String(data: bytes, encoding: .utf8) else {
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

  func testReadOnlyDefaultNeverAcceptsEditOperations() async throws {
    let ready = expectation(description: "Read-only note mounted")
    let owner = makeOwner { status in
      XCTAssertEqual(status, .ready)
      ready.fulfill()
    }
    let window = try mount(owner)
    defer {
      owner.revoke()
      window.isHidden = true
    }
    let mounted = await XCTWaiter().fulfillment(of: [ready], timeout: Self.initialLoadWait)
    XCTAssertEqual(mounted, .completed)
    XCTAssertFalse(owner.sendFormatting(.bold))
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
    let window = try mount(owner)
    defer {
      owner.revoke()
      window.isHidden = true
    }
    let mounted = await XCTWaiter().fulfillment(of: [ready], timeout: Self.initialLoadWait)
    XCTAssertEqual(mounted, .completed)

    let late = expectation(description: "Revoked snapshot delivered")
    late.isInverted = true
    XCTAssertTrue(owner.requestSnapshot { _ in late.fulfill() })
    admission.isCurrent = false
    XCTAssertFalse(owner.recheckAdmission())
    admission.isCurrent = true
    XCTAssertFalse(owner.requestSnapshot { _ in late.fulfill() })
    XCTAssertTrue(owner.view.subviews.isEmpty)
    let discarded = await XCTWaiter().fulfillment(of: [late], timeout: 2.2)
    XCTAssertEqual(discarded, .completed)
  }

  private func makeOwner(
    editingAdmitted: (@MainActor () -> Bool)? = nil,
    onStatus: @escaping @MainActor (OCNoteReadOnlyController.Status) -> Void
  ) -> OCNoteReadOnlyController {
    let presentation = OCNoteReadOnlyController.Presentation(
      label: "Synthetic note", imageLabel: "Offline image",
      foreground: 0x171717, background: 0xFFFFFF, dark: false)
    let document = Data(Self.note.utf8)
    if let editingAdmitted {
      return OCNoteReadOnlyController(
        document: document, presentation: presentation, admitted: { true },
        editingAdmitted: editingAdmitted, onStatus: onStatus)
    }
    return OCNoteReadOnlyController(
      document: document, presentation: presentation, admitted: { true }, onStatus: onStatus)
  }

  private func mount(_ controller: OCNoteReadOnlyController) throws -> UIWindow {
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = controller
    window.isHidden = false
    return window
  }
}

@MainActor
final class OCNoteTestAdmission {
  var isCurrent = true
}
