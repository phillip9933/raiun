import Foundation
import UIKit
import WebKit
import XCTest

@testable import Raiun

@MainActor
final class OCNoteReadOnlyViewTests: XCTestCase {
  private static let initialLoadWait = TimeInterval(
    OCNoteReadOnlyController.initialLoadTimeoutSeconds + 3)
  private static let note =
    #"{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Synthetic note","marks":[{"type":"bold"}]}]}]}"#

  func testOnlyPinnedLiteralGETAssetsAreAvailable() throws {
    let assets = OCNoteReadOnlyAssets()
    XCTAssertTrue(assets.verified)
    let base = OCNoteReadOnlyAssets.base
    let page = OCNoteReadOnlyAssets.page
    for permitted in [page, base + "editor.css", base + "editor.js"] {
      XCTAssertTrue(assets.allows(URLRequest(url: try XCTUnwrap(URL(string: permitted)))))
    }
    for rejected in [
      base + "NOTICE.txt", base + "%65ditor.js", base + "folder/../editor.css",
      page + "?x=1", page + "#section", "raiun-ocnote://editor:1/ocnote/index.html",
      "raiun-ocnote://user@editor/ocnote/index.html", "raiun-ocnote://other/ocnote/index.html",
      "https://editor/ocnote/index.html", "file:///ocnote/index.html",
    ] {
      XCTAssertFalse(assets.allows(URLRequest(url: try XCTUnwrap(URL(string: rejected)))))
    }
    var post = URLRequest(url: try XCTUnwrap(URL(string: page)))
    post.httpMethod = "POST"
    XCTAssertFalse(assets.allows(post))
    assets.retire()
    XCTAssertFalse(assets.allows(URLRequest(url: try XCTUnwrap(URL(string: page)))))
  }

  func testPinnedFormattedNoteOpensOneReadOnlyViewAndRevokesIt() async throws {
    let ready = expectation(description: "One read-only status")
    ready.assertForOverFulfill = true
    let controller = makeOwner(Data(Self.note.utf8)) { status in
      XCTAssertEqual(status, .ready)
      ready.fulfill()
    }
    let (window, previousKey) = try mount(controller)
    defer { unmount(window, previousKey: previousKey) }

    let result = await XCTWaiter().fulfillment(of: [ready], timeout: Self.initialLoadWait)
    XCTAssertEqual(result, .completed)
    let webView = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? WKWebView }.first)
    XCTAssertFalse(webView.isHidden)
    XCTAssertFalse(webView.configuration.websiteDataStore.isPersistent)
    controller.revoke()
    XCTAssertTrue(webView.isHidden)
    XCTAssertNil(webView.superview)
    XCTAssertFalse(controller.recheckAdmission())
  }

  func testInvalidUTF8BOMAndOversizedInputNeverOpenWebKit() {
    for input in [
      Data([0xFF]), Data([0xEF, 0xBB, 0xBF]), Data(repeating: 0x20, count: 262_145),
    ] {
      var statuses: [OCNoteReadOnlyController.Status] = []
      let controller = makeOwner(input) { statuses.append($0) }
      controller.loadViewIfNeeded()
      controller.viewDidAppear(false)
      controller.viewDidAppear(false)
      XCTAssertEqual(statuses, [.unsupported])
      XCTAssertTrue(controller.view.subviews.isEmpty)
    }
  }

  func testBundleRejectsUnsupportedSchemaWithoutDisplayingDocument() async throws {
    let rejected = expectation(description: "Unsupported schema status")
    let controller = makeOwner(Data(#"{"type":"wrong"}"#.utf8)) { status in
      XCTAssertEqual(status, .unsupported)
      rejected.fulfill()
    }
    let (window, previousKey) = try mount(controller)
    defer { unmount(window, previousKey: previousKey) }

    let result = await XCTWaiter().fulfillment(of: [rejected], timeout: Self.initialLoadWait)
    XCTAssertEqual(result, .completed)
    XCTAssertTrue(controller.view.subviews.isEmpty)
  }

  func testRevocationDuringPreparationCannotReopenOrSignal() async {
    let late = expectation(description: "Late WebKit status")
    late.isInverted = true
    let admission = OCNoteTestAdmission()
    let controller = makeOwner(
      Data(Self.note.utf8), admitted: { admission.isCurrent }, status: { _ in late.fulfill() })
    controller.loadViewIfNeeded()
    controller.viewDidAppear(false)
    admission.isCurrent = false
    XCTAssertFalse(controller.recheckAdmission())
    admission.isCurrent = true
    controller.viewDidAppear(false)
    let result = await XCTWaiter().fulfillment(of: [late], timeout: 1)
    XCTAssertEqual(result, .completed)
    XCTAssertTrue(controller.view.subviews.isEmpty)
  }

  private func makeOwner(
    _ input: Data, admitted: @escaping @MainActor () -> Bool = { true },
    status: @escaping @MainActor (OCNoteReadOnlyController.Status) -> Void
  ) -> OCNoteReadOnlyController {
    OCNoteReadOnlyController(
      document: input,
      presentation: .init(
        label: "Synthetic note", imageLabel: "Offline image",
        foreground: 0x171717, background: 0xFFFFFF, dark: false),
      admitted: admitted, onStatus: status)
  }

  private func mount(_ controller: OCNoteReadOnlyController) throws -> (UIWindow, UIWindow?) {
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        .first { $0.activationState == .foregroundActive })
    let previousKey = scene.windows.first { $0.isKeyWindow }
    let window = UIWindow(windowScene: scene)
    window.frame = scene.coordinateSpace.bounds
    window.rootViewController = controller
    window.makeKeyAndVisible()
    return (window, previousKey)
  }

  private func unmount(_ window: UIWindow, previousKey: UIWindow?) {
    window.isHidden = true
    window.rootViewController = nil
    previousKey?.makeKey()
  }
}
