#if DEBUG
  import Foundation
  import SwiftUI
  import UIKit
  import XCTest
  @testable import Raiun

  @MainActor
  private final class GuestPermissionsRenderingHost: UIHostingController<AnyView> {
    private let appeared: XCTestExpectation
    private var announced = false
    private var layout: XCTestExpectation?
    init(root: AnyView, appeared: XCTestExpectation) {
      self.appeared = appeared
      super.init(rootView: root)
    }
    required init?(coder: NSCoder) { return nil }
    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      if !announced {
        announced = true
        appeared.fulfill()
      }
    }
    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      if let layout, view.window != nil {
        self.layout = nil
        layout.fulfill()
      }
    }
    func awaitLayout(_ expectation: XCTestExpectation) {
      layout = expectation
      view.setNeedsLayout()
      view.layoutIfNeeded()
    }
  }

  /// Captures the actual section with real parsed synthetic data, not the full Sharing journey.
  @MainActor
  final class GuestPermissionsRenderingTests: XCTestCase {
    func testPopulatedGuestSectionNativeCaptureInLightAndDark() async throws {
      try await render(empty: false)
    }
    func testEmptyGuestSectionNativeCaptureInLightAndDark() async throws {
      try await render(empty: true)
    }

    private func render(empty: Bool) async throws {
      for (theme, style) in [("light", UIUserInterfaceStyle.light), ("dark", .dark)] {
        let h = GuestPermissionsHarness()
        let model = GuestPermissionsController()
        await model.load(
          using: h.services(context: try h.context(), list: { try await h.listing(empty: empty) }))?
          .value
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(model.listing?.guests.count, empty ? 0 : 1)
        let view = NavigationStack {
          List {
            GuestPermissionsSection(controller: model, supported: true, canBegin: true) {
              XCTFail("Mounting the read-only section must not automatically request inventory")
            }
          }
          .navigationTitle("Sharing")
          .safeAreaInset(edge: .bottom) {
            Button("Close") { model.invalidate() }.padding()
          }
        }.tint(RaiunTheme.accent)
        try await capture(
          AnyView(view), name: "guests-\(empty ? "empty" : "populated")-\(theme)", style: style)
        XCTAssertEqual(h.store.items, [h.data.item])
        XCTAssertTrue(h.store.library.offline.isEmpty)
        XCTAssertTrue(h.store.library.transfers.isEmpty)
      }
    }

    private func capture(_ root: AnyView, name: String, style: UIUserInterfaceStyle) async throws {
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previousKey = scene.windows.first { $0.isKeyWindow }
      let appeared = expectation(description: "\(name) appeared")
      let host = GuestPermissionsRenderingHost(root: root, appeared: appeared)
      let window = UIWindow(windowScene: scene)
      window.frame = scene.coordinateSpace.bounds
      window.overrideUserInterfaceStyle = style
      host.overrideUserInterfaceStyle = style
      host.view.backgroundColor = .systemBackground
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        window.isHidden = true
        window.rootViewController = nil
        previousKey?.makeKey()
      }
      let mounted = await XCTWaiter().fulfillment(of: [appeared], timeout: 5)
      XCTAssertEqual(mounted, .completed)
      let layout = expectation(description: "\(name) layout")
      host.awaitLayout(layout)
      let settled = await XCTWaiter().fulfillment(of: [layout], timeout: 5)
      XCTAssertEqual(settled, .completed)
      XCTAssertEqual(host.view.bounds.width, scene.coordinateSpace.bounds.width, accuracy: 0.5)
      let format = UIGraphicsImageRendererFormat()
      format.scale = scene.screen.scale
      format.opaque = true
      var drawn = false
      let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
        drawn = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
      }
      XCTAssertTrue(drawn)
      let pixels = try XCTUnwrap(image.cgImage)
      XCTAssertGreaterThan(pixels.width, 0)
      XCTAssertGreaterThan(pixels.height, 0)
      XCTAssertGreaterThan(try XCTUnwrap(image.pngData()).count, 0)
      let attachment = XCTAttachment(image: image)
      attachment.name =
        "\(mounted == .completed && settled == .completed && drawn ? "native" : "incomplete-native")-\(name)"
      attachment.lifetime = .keepAlways
      add(attachment)
      let scope = XCTAttachment(
        string:
          "Synthetic hosted Guest invitations section only; real client/parser and in-memory transport. OS \(UIDevice.current.systemVersion); style \(host.traitCollection.userInterfaceStyle.rawValue); native category \(host.traitCollection.preferredContentSizeCategory.rawValue). Not a full Sharing journey, .all audit, VoiceOver, live server or physical acceptance."
      )
      scope.name = "\(name)-scope"
      scope.lifetime = .keepAlways
      add(scope)
    }
  }
#endif
