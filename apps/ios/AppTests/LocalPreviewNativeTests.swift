#if DEBUG
  import Foundation
  import QuickLook
  import RaiunCore
  import SwiftUI
  import UIKit
  import XCTest
  @testable import Raiun

  @MainActor
  private final class PreviewWindowController: UIHostingController<AnyView> {
    private let appeared: XCTestExpectation
    private var announced = false

    init(presenter: LocalPreviewPresenter, appeared: XCTestExpectation) {
      self.appeared = appeared
      super.init(
        rootView: AnyView(
          Text("Synthetic local preview")
            .background(
              LocalPreviewAnchor(presenter: presenter).frame(width: 0, height: 0).allowsHitTesting(
                false))))
    }
    required init?(coder: NSCoder) { return nil }
    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      if !announced {
        announced = true
        appeared.fulfill()
      }
    }
  }

  @MainActor
  private final class PendingPreviewWindowController: UIViewController {
    private let appeared: XCTestExpectation
    private var announced = false
    private(set) var requestedPreview: QLPreviewController?

    init(appeared: XCTestExpectation) {
      self.appeared = appeared
      super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { return nil }
    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      if !announced {
        announced = true
        appeared.fulfill()
      }
    }

    // Observe the real UIKit call without depending on the parent's presented
    // relationship being populated synchronously during a pending transition.
    override func present(
      _ viewControllerToPresent: UIViewController, animated flag: Bool,
      completion: (() -> Void)? = nil
    ) {
      requestedPreview = viewControllerToPresent as? QLPreviewController
      super.present(viewControllerToPresent, animated: flag, completion: completion)
    }
  }

  @MainActor
  final class LocalPreviewNativeTests: XCTestCase {
    @MainActor
    private final class PreviewCleanup {
      var lifetime: LocalPreviewLifetime?
      var canRemoveFixture: Bool { lifetime?.isFinished != false }
    }

    func testExactScopedAnchorPresentsInsideExistingSheet() async throws {
      let cleanup = PreviewCleanup()
      let h = try LocalPreviewHarness(test: self, mayRemoveFixture: { cleanup.canRemoveFixture })
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previousKey = scene.windows.first { $0.isKeyWindow }
      let presenter = LocalPreviewPresenter()
      let scope = LocalPreviewPresentationHost()
      let sheetMounted = expectation(description: "The search sheet appeared")
      var didMount = false
      let host = UIHostingController(
        rootView: Text("Synthetic browser")
          .sheet(isPresented: .constant(true)) {
            Text("Synthetic search")
              .background(LocalPreviewAnchor(host: scope).frame(width: 0, height: 0))
              .onAppear {
                // The underlying sheet can appear again after Quick Look dismisses.
                guard !didMount else { return }
                didMount = true
                sheetMounted.fulfill()
              }
          })
      let window = UIWindow(windowScene: scene)
      window.rootViewController = host
      window.makeKeyAndVisible()
      presenter.attach(host)
      defer {
        presenter.invalidate()
        window.isHidden = true
        window.rootViewController = nil
        previousKey?.makeKey()
      }
      let mounted = await XCTWaiter().fulfillment(of: [sheetMounted], timeout: 5)
      XCTAssertEqual(mounted, .completed)
      guard mounted == .completed else { return }
      let exactHost = try XCTUnwrap(scope.controller)
      XCTAssertTrue(exactHost.viewIfLoaded?.window === window)
      let existingSheet = try XCTUnwrap(host.presentedViewController)
      if let transition = existingSheet.transitionCoordinator {
        let ready = XCTestExpectation(description: "Search presentation transition finished")
        if transition.animate(alongsideTransition: nil, completion: { _ in ready.fulfill() })
          || existingSheet.isBeingPresented
        {
          let settled = await XCTWaiter().fulfillment(of: [ready], timeout: 3)
          XCTAssertEqual(settled, .completed)
          guard settled == .completed else { return }
        }
      }
      XCTAssertTrue(scope.resolvedPresenter() === existingSheet)
      let previewPresented = expectation(description: "The scoped preview appeared")
      let clock = ContinuousClock()
      let startedAt = clock.now
      let lifetime = try presenter.present(
        record: h.record, account: h.data.account, admission: UUID(), scopedHost: scope,
        current: { true }, fileURL: { try h.catalog.fileURL(for: h.record) },
        onPresented: { receipt in
          XCTAssertEqual(receipt.request.record, h.record)
          previewPresented.fulfill()
        })
      cleanup.lifetime = lifetime
      // A fresh Simulator starts the Quick Look UI service on the first request.
      let visible = await XCTWaiter().fulfillment(of: [previewPresented], timeout: 15)
      let nested = existingSheet.presentedViewController
      let evidence = XCTAttachment(
        string: """
          elapsed=\(startedAt.duration(to: clock.now)) receipt=\(visible == .completed)
          window-key=\(window.isKeyWindow) scene-active=\(scene.activationState == .foregroundActive)
          base-sheet-reciprocal=\(host.presentedViewController === existingSheet)
          base-sheet-in-window=\(existingSheet.viewIfLoaded?.window === window)
          nested-is-preview=\(nested is QLPreviewController)
          nested-presenter-is-base-sheet=\(nested?.presentingViewController === existingSheet)
          nested-in-window=\(nested?.viewIfLoaded?.window === window)
          nested-presenting=\(nested?.isBeingPresented == true)
          """)
      evidence.name = "native-scoped-quick-look-presentation"
      evidence.lifetime = .keepAlways
      add(evidence)
      XCTAssertEqual(visible, .completed)
      XCTAssertTrue(host.presentedViewController === existingSheet)
      if visible == .completed { XCTAssertNil(scope.resolvedPresenter()) }
      presenter.dismiss(lifetime)
      let deadline = clock.now.advanced(by: .seconds(5))
      while !lifetime.isFinished && clock.now < deadline {
        try await Task.sleep(for: .milliseconds(100))
      }
      XCTAssertTrue(
        lifetime.isFinished, "Quick Look did not acknowledge dismissal of the scoped preview.")
    }

    func testRealImmediateDismissalWaitsForPendingPresentationAndNeverRecordsReceipt() async throws
    {
      let h = try LocalPreviewHarness(test: self)
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previousKey = scene.windows.first { $0.isKeyWindow }
      let presenter = LocalPreviewPresenter()  // Actual production transition gate.
      let mounted = expectation(description: "Native host mounted for immediate dismissal")
      let host = PendingPreviewWindowController(appeared: mounted)
      let window = UIWindow(windowScene: scene)
      window.rootViewController = host
      window.makeKeyAndVisible()
      // This runs before the harness teardown removes its synthetic bytes,
      // including when an assertion throws while presentation is still pending.
      addTeardownBlock {
        await presenter.invalidateAndWait()
        await MainActor.run {
          window.isHidden = true
          window.rootViewController = nil
          previousKey?.makeKey()
        }
      }
      let mountResult = await XCTWaiter().fulfillment(of: [mounted], timeout: 5)
      XCTAssertEqual(mountResult, .completed)
      presenter.attach(host)
      let finished = expectation(description: "Pending presentation actually dismissed")
      var controller: QLPreviewController?
      var receipts = 0
      var finishes = 0
      let lifetime = try presenter.present(
        record: h.record, account: h.data.account, admission: h.store.recents.admissionTicket,
        current: { true }, fileURL: { try h.catalog.fileURL(for: h.record) },
        onPresented: { _ in receipts += 1 },
        onFinished: {
          finishes += 1
          XCTAssertEqual(receipts, 0)
          XCTAssertNil(host.presentedViewController)
          XCTAssertNotNil(controller)
          XCTAssertNil(controller?.presentingViewController)
          XCTAssertNil(controller?.viewIfLoaded?.window)
          XCTAssertNil(controller?.dataSource)
          XCTAssertTrue(FileManager.default.fileExists(atPath: h.url.path))
          finished.fulfill()
        })
      presenter.dismiss(lifetime)  // No suspension between admission and revocation.
      XCTAssertEqual(receipts, 0)
      XCTAssertEqual(finishes, 0)
      XCTAssertFalse(lifetime.isFinished)
      XCTAssertTrue(FileManager.default.fileExists(atPath: h.url.path))
      controller = try XCTUnwrap(host.requestedPreview)
      XCTAssertNotNil(controller?.dataSource)
      let dismissalResult = await XCTWaiter().fulfillment(of: [finished], timeout: 10)
      XCTAssertEqual(dismissalResult, .completed)
      guard dismissalResult == .completed else { return }
      await lifetime.waitUntilFinished()
      XCTAssertTrue(lifetime.isFinished)
      XCTAssertEqual(receipts, 0)
      XCTAssertEqual(finishes, 1)
      try h.catalog.remove(h.record)
      XCTAssertFalse(FileManager.default.fileExists(atPath: h.url.path))
      try await h.load()
      XCTAssertTrue(h.store.recents.entries.isEmpty)
      presenter.previewControllerDidDismiss(try XCTUnwrap(controller))
      XCTAssertEqual(finishes, 1)
    }

    func testRealDismissalLifetimeSettlesBeforeCallerRemovesBackingFile() async throws {
      let h = try LocalPreviewHarness(test: self)
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previousKey = scene.windows.first { $0.isKeyWindow }
      let presenter = LocalPreviewPresenter()  // Actual UIKit, no lifecycle driver.
      let mounted = expectation(description: "SwiftUI anchor mounted for lifetime test")
      let host = PreviewWindowController(presenter: presenter, appeared: mounted)
      let window = UIWindow(windowScene: scene)
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        presenter.invalidate()
        window.isHidden = true
        window.rootViewController = nil
        previousKey?.makeKey()
      }
      let mountResult = await XCTWaiter().fulfillment(of: [mounted], timeout: 5)
      XCTAssertEqual(mountResult, .completed)
      let appeared = expectation(description: "Actual Quick Look presentation completed")
      let finished = expectation(description: "Actual Quick Look dismissal completed")
      var controller: QLPreviewController?
      var receipts = 0
      var finishes = 0
      let admission = h.store.recents.admissionTicket
      let lifetime = try presenter.present(
        record: h.record, account: h.data.account, admission: admission,
        current: {
          h.store.selectedAccount == h.data.account && h.store.recents.admissionTicket == admission
        },
        fileURL: { try h.catalog.fileURL(for: h.record) },
        onPresented: { receipt in
          receipts += 1
          h.store.recordPreview(receipt)
          appeared.fulfill()
        },
        onFinished: {
          finishes += 1
          XCTAssertNotNil(controller)
          XCTAssertNil(controller?.presentingViewController)
          XCTAssertNil(controller?.viewIfLoaded?.window)
          XCTAssertNil(controller?.dataSource)
          XCTAssertTrue(FileManager.default.fileExists(atPath: h.url.path))
          finished.fulfill()
        })
      let appearanceResult = await XCTWaiter().fulfillment(of: [appeared], timeout: 10)
      XCTAssertEqual(appearanceResult, .completed)
      controller = try XCTUnwrap(host.presentedViewController as? QLPreviewController)
      XCTAssertFalse(lifetime.isFinished)
      XCTAssertTrue(FileManager.default.fileExists(atPath: h.url.path))
      presenter.dismiss(lifetime)
      let dismissalResult = await XCTWaiter().fulfillment(of: [finished], timeout: 10)
      XCTAssertEqual(dismissalResult, .completed)
      guard dismissalResult == .completed else { return }
      await lifetime.waitUntilFinished()
      XCTAssertTrue(lifetime.isFinished)
      XCTAssertEqual(receipts, 1)
      XCTAssertEqual(finishes, 1)
      XCTAssertNil(controller?.presentingViewController)
      // Synthetic test-owned bytes model the future online lease. Ordinary
      // Offline presentation does not delete the user's saved record.
      try h.catalog.remove(h.record)
      XCTAssertFalse(FileManager.default.fileExists(atPath: h.url.path))
      try await h.load()
      XCTAssertEqual(h.store.recents.entries.map(\.resourceID), [h.data.item.id])
      presenter.previewControllerDidDismiss(try XCTUnwrap(controller))
      XCTAssertEqual(finishes, 1)
    }

    func testRealZeroSizeSwiftUIAnchorPresentsQuickLookAndRecordsPresentation() async throws {
      let h = try LocalPreviewHarness(test: self)
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previousKey = scene.windows.first { $0.isKeyWindow }
      let presenter = LocalPreviewPresenter()  // Actual UIKit and QL.canPreview; no test driver.
      let mounted = expectation(description: "SwiftUI anchor mounted")
      let host = PreviewWindowController(presenter: presenter, appeared: mounted)
      let window = UIWindow(windowScene: scene)
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        presenter.invalidate()
        window.isHidden = true
        window.rootViewController = nil
        previousKey?.makeKey()
      }
      let mountResult = await XCTWaiter().fulfillment(of: [mounted], timeout: 5)
      XCTAssertEqual(mountResult, .completed)
      let presented = expectation(description: "Quick Look presented after viewDidAppear")
      var receiptCount = 0
      let admission = h.store.recents.admissionTicket
      try presenter.present(
        record: h.record, account: h.data.account, admission: admission,
        current: {
          h.store.selectedAccount == h.data.account && h.store.recents.admissionTicket == admission
        },
        fileURL: { try h.catalog.fileURL(for: h.record) },
        onPresented: { receipt in
          receiptCount += 1
          h.store.recordPreview(receipt)
          presented.fulfill()
        })
      let presentationResult = await XCTWaiter().fulfillment(of: [presented], timeout: 10)
      XCTAssertEqual(presentationResult, .completed)
      XCTAssertEqual(receiptCount, 1)
      let quickLook = try XCTUnwrap(host.presentedViewController as? QLPreviewController)
      XCTAssertNotNil(quickLook.viewIfLoaded?.window)
      try await h.load()
      XCTAssertEqual(h.store.recents.entries.map(\.resourceID), [h.data.item.id])
      let dismissed = expectation(description: "Quick Look dismissed")
      // Same invalidation-first order as the native dismissal delegate.
      presenter.invalidate(dismiss: false)
      quickLook.dismiss(animated: false) {
        presenter.previewControllerDidDismiss(quickLook)
        dismissed.fulfill()
      }
      let dismissalResult = await XCTWaiter().fulfillment(of: [dismissed], timeout: 5)
      XCTAssertEqual(dismissalResult, .completed)
      XCTAssertNil(quickLook.presentingViewController)
    }
  }
#endif
