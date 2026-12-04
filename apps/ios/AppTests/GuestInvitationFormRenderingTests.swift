#if DEBUG
  import Combine
  import Foundation
  import SwiftUI
  import UIKit
  import XCTest
  @testable import Raiun

  @MainActor
  private final class GuestInvitationFormHost: UIHostingController<AnyView> {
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

  /// Synthetic native form renders, not full Sharing/input/audit or background acceptance.
  @MainActor
  final class GuestInvitationFormRenderingTests: XCTestCase {
    func testReviewAndAdmissionClosedNativeRendersClearRecipientWithoutSendingInLightAndDark()
      async throws
    {
      for (theme, style) in [("light", UIUserInterfaceStyle.light), ("dark", .dark)] {
        let h = try GuestInvitationAppHarness()
        let form = try await h.form()
        XCTAssertTrue(h.model.formIsCurrent(form))
        XCTAssertTrue(h.store.guestPermissionsContextIsCurrent(form.source))
        let model = GuestInvitationFormModel()
        model.setEmail(h.draft.email)
        model.setRole(h.draft.roleID)
        model.prepareReview(roles: form.roles)
        let effects = GuestInvitationAppEffects()
        let admitted = expectation(description: "\(theme) form reached SwiftUI admission")
        let view = GuestInvitationCreateView(
          context: form, controller: h.model, model: model,
          current: {
            if effects.currentChecks == 0 { admitted.fulfill() }
            effects.currentChecks += 1
            return true
          },
          onSend: { _ in
            effects.creates += 1
            XCTFail("Mount/review/close must never send an invitation")
          }, onCancel: {}
        )
        .environmentObject(h.store)
        // The standalone UIKit host does not provide the application's SwiftUI Scene.
        .environment(\.scenePhase, .active)
        .tint(RaiunTheme.accent)
        let scene = try XCTUnwrap(
          UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        XCTAssertEqual(scene.activationState, .foregroundActive)
        let previousKey = scene.windows.first { $0.isKeyWindow }
        let appeared = expectation(description: "Form appeared")
        let host = GuestInvitationFormHost(root: AnyView(view), appeared: appeared)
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
        let rendered = await XCTWaiter().fulfillment(of: [admitted], timeout: 5)
        XCTAssertEqual(rendered, .completed)
        try await layout(host, name: "review")
        XCTAssertGreaterThan(effects.currentChecks, 0)
        XCTAssertNotNil(model.review)
        capture(host, name: "guest-invitation-review-\(theme)", scene: scene)
        let cleared = expectation(description: "Closed admission clears private form fields")
        let observer = model.objectWillChange.sink {
          if model.email.isEmpty && model.roleID.isEmpty && model.review == nil && !effects.cleared
          {
            effects.cleared = true
            cleared.fulfill()
          }
        }
        h.model.close(presentationID: h.source.sharing.id)
        XCTAssertFalse(h.model.formIsCurrent(form))
        let closed = await XCTWaiter().fulfillment(of: [cleared], timeout: 5)
        observer.cancel()
        XCTAssertEqual(closed, .completed)
        XCTAssertEqual(model.email, "")
        XCTAssertEqual(model.roleID, "")
        XCTAssertNil(model.review)
        try await layout(host, name: "closed")
        capture(host, name: "guest-invitation-admission-closed-\(theme)", scene: scene)
        XCTAssertEqual(effects.creates, 0)
        let requests = await h.transport.recorded()
        XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
      }
    }
    private func layout(_ host: GuestInvitationFormHost, name: String) async throws {
      let ready = expectation(description: "\(name) native layout")
      host.awaitLayout(ready)
      let result = await XCTWaiter().fulfillment(of: [ready], timeout: 5)
      XCTAssertEqual(result, .completed)
    }
    private func capture(_ host: GuestInvitationFormHost, name: String, scene: UIWindowScene) {
      XCTAssertEqual(host.view.bounds.width, scene.coordinateSpace.bounds.width, accuracy: 0.5)
      XCTAssertEqual(host.view.bounds.height, scene.coordinateSpace.bounds.height, accuracy: 0.5)
      let format = UIGraphicsImageRendererFormat()
      format.scale = scene.screen.scale
      format.opaque = true
      var drawn = false
      let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
        drawn = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
      }
      XCTAssertTrue(drawn)
      let capture = XCTAttachment(image: image)
      capture.name = name
      capture.lifetime = .keepAlways
      add(capture)
      let scope = XCTAttachment(
        string:
          "Synthetic native Guest invitation form; no send, sockets or credentials. OS \(UIDevice.current.systemVersion), style \(host.traitCollection.userInterfaceStyle.rawValue), native category \(host.traitCollection.preferredContentSizeCategory.rawValue), native scene activation \(scene.activationState.rawValue). The hosted SwiftUI phase is fixed to active. Closure comes from the real application controller. Physical lifecycle and accessibility acceptance are outside this capture."
      )
      scope.name = "\(name)-scope"
      scope.lifetime = .keepAlways
      add(scope)
    }
  }
#endif
