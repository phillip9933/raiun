#if DEBUG
  import Combine
  import Foundation
  import RaiunCore
  import SwiftUI
  import UIKit
  import XCTest
  @testable import Raiun

  @MainActor
  final class AppLockSceneHostTests: XCTestCase {
    @MainActor
    private final class HeldDismissalRoot: UIViewController {
      let content: UIViewController
      let completed: XCTestExpectation
      private(set) var dismissals = 0
      private var completion: (() -> Void)?
      private var announced = false
      var failFirstDismissal: Bool?
      var onFailedDismissal: (() -> Void)?

      init(content: UIViewController, completed: XCTestExpectation) {
        self.content = content
        self.completed = completed
        super.init(nibName: nil, bundle: nil)
      }
      required init?(coder: NSCoder) { return nil }
      override func viewDidLoad() {
        super.viewDidLoad()
        addChild(content)
        content.view.frame = view.bounds
        content.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(content.view)
        content.didMove(toParent: self)
      }
      override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        dismissals += 1
        if dismissals == 1, let deliverEarly = failFirstDismissal {
          if deliverEarly { completion?() }
          onFailedDismissal?()
          return
        }
        super.dismiss(animated: flag) { [weak self] in
          guard let self, !self.announced, let completion else {
            completion?()
            return
          }
          self.announced = true
          self.completion = completion
          self.completed.fulfill()
        }
      }
      func deliverCompletion() {
        let callback = completion
        completion = nil
        callback?()
      }
    }

    @MainActor
    private final class NewTransitionFlagModal: UIViewController {
      var reportsNewPresentation = false
      override var isBeingPresented: Bool { reportsNewPresentation || super.isBeingPresented }
    }

    @MainActor
    private final class Mounted {
      let fixture: AppLockHostedHarness
      let owner = AppLockSceneHost.Owner()
      let scene: UIWindowScene
      let window: UIWindow
      let container: AppLockSceneHost.Container
      let previousKey: UIWindow?
      let heldRoot: HeldDismissalRoot?

      init(
        _ test: XCTestCase, enabled: Bool = false, malformedSettings: Bool = false,
        heldDismissal: XCTestExpectation? = nil
      ) throws {
        fixture = try AppLockHostedHarness(test, enabled: enabled, accounts: [UITestFiles.account])
        fixture.access.unregisterScene(fixture.scene, at: ProcessInfo.processInfo.systemUptime)
        if malformedSettings {
          let file = fixture.root.appendingPathComponent("settings/AppLock/settings.json")
          try Data("{\"version\":99}".utf8).write(
            to: file, options: [.atomic, .completeFileProtection])
          try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        scene = try XCTUnwrap(
          UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previousKey = scene.windows.first { $0.isKeyWindow }
        window = UIWindow(windowScene: scene)
        let mountedContainer = owner.makeContainer(store: fixture.store, preferredScheme: .light)
        container = mountedContainer
        heldRoot = heldDismissal.map { HeldDismissalRoot(content: mountedContainer, completed: $0) }
        window.rootViewController = heldRoot ?? container
        window.makeKeyAndVisible()
        test.addTeardownBlock { [self] in
          await MainActor.run {
            container.coordinator?.dispose()
            window.isHidden = true
            window.rootViewController = nil
            container.coordinator?.reconcile()
            previousKey?.makeKey()
          }
        }
      }

      var coordinator: AppLockSceneHost.Coordinator {
        get throws { try XCTUnwrap(container.coordinator) }
      }

      func send(_ notification: Notification.Name) {
        NotificationCenter.default.post(name: notification, object: scene)
      }
    }

    private func appeared(_ host: AppLockSceneHost.HostingRoot) async -> Bool {
      if host.appeared { return true }
      let ready = expectation(description: "Owned native hosting controller appeared")
      var announced = false
      let original = host.changed
      host.changed = {
        original?()
        if host.appeared && !announced {
          announced = true
          ready.fulfill()
        }
      }
      defer { host.changed = original }
      return await XCTWaiter().fulfillment(of: [ready], timeout: 5) == .completed
    }

    private func open(_ mounted: Mounted) async throws -> AppLockSceneHost.Coordinator {
      await mounted.fixture.store.startRestorationIfNeeded().value
      let coordinator = try mounted.coordinator
      let host = try XCTUnwrap(
        mounted.container.children.compactMap { $0 as? AppLockSceneHost.HostingRoot }.first)
      let didAppear = await appeared(host)
      XCTAssertTrue(didAppear)
      XCTAssertTrue(coordinator.privacy.isHidden)
      return coordinator
    }

    func testSameSceneDifferentWindowReparentIsLatchedAndBlockedBeforeOldSeal() async throws {
      let mounted = try Mounted(self)
      let old = try await open(mounted)
      let permit = try mounted.fixture.access.captureAdmission()
      let moved = UIWindow(windowScene: mounted.scene)
      var observed = false
      let observer = mounted.fixture.access.objectWillChange.sink {
        if mounted.container.rejectedAttachment {
          observed = true
          XCTAssertTrue(moved.isHidden)
          XCTAssertFalse(moved.isUserInteractionEnabled)
          XCTAssertTrue(moved.accessibilityElementsHidden)
        }
      }
      mounted.window.isHidden = true
      mounted.window.rootViewController = nil
      moved.rootViewController = mounted.container
      moved.makeKeyAndVisible()
      XCTAssertTrue(mounted.container.rejectedAttachment)
      XCTAssertTrue(moved.isHidden)
      XCTAssertFalse(moved.isUserInteractionEnabled)
      XCTAssertTrue(moved.accessibilityElementsHidden)
      XCTAssertTrue(observed)
      XCTAssertFalse(mounted.fixture.access.accepts(permit))
      XCTAssertFalse(mounted.fixture.store.contentIsReady)
      XCTAssertEqual(mounted.fixture.content.reads, 1)
      moved.rootViewController = nil
      XCTAssertNil(old.privacy.rootViewController)
      // Rejection survives terminal owner cleanup, even on a deliberate later attachment attempt.
      moved.isUserInteractionEnabled = true
      moved.accessibilityElementsHidden = false
      moved.rootViewController = mounted.container
      moved.makeKeyAndVisible()
      mounted.owner.attach(mounted.container)
      XCTAssertTrue(moved.isHidden)
      XCTAssertFalse(moved.isUserInteractionEnabled)
      XCTAssertTrue(mounted.container.rejectedAttachment)
      XCTAssertEqual(mounted.fixture.content.reads, 1)
      moved.rootViewController = nil
      withExtendedLifetime(observer) {}
    }

    func testProtectedRootIsNotConstructedBeforeActualSceneAttachmentEvenWhenReady() async throws {
      let h = try AppLockHostedHarness(self)
      await h.store.restore()
      XCTAssertTrue(h.store.contentIsReady)
      let owner = AppLockSceneHost.Owner()
      let container = owner.makeContainer(store: h.store, preferredScheme: nil)
      container.loadViewIfNeeded()
      XCTAssertNil(container.coordinator)
      XCTAssertTrue(container.children.isEmpty)
      XCTAssertEqual(h.content.reads, 1)
    }

    func testDeactivationCoversSynchronouslyAndSameHostReturnNeedsNoNewLayout() async throws {
      let mounted = try Mounted(self)
      let coordinator = try await open(mounted)
      let content = try XCTUnwrap(mounted.container.children.first)
      let key = mounted.scene.windows.first { $0.isKeyWindow }
      if coordinator.presentationObservation.revision == nil {
        let firstAdmission = expectation(description: "Initial native presentation published")
        let initial = coordinator.presentationObservation.$revision
          .compactMap { $0 }
          .prefix(1)
          .sink { _ in firstAdmission.fulfill() }
        let result = await XCTWaiter().fulfillment(of: [firstAdmission], timeout: 5)
        XCTAssertEqual(result, .completed)
        withExtendedLifetime(initial) {}
      }
      let initialObservation = try XCTUnwrap(coordinator.presentationObservation.revision)
      let acknowledged = expectation(description: "Native presentation publishes readmission")
      let observation = coordinator.presentationObservation.$revision.dropFirst().sink { _ in
        XCTAssertTrue(coordinator.privacy.isHidden)
        acknowledged.fulfill()
      }
      mounted.send(UIScene.willDeactivateNotification)
      XCTAssertFalse(coordinator.privacy.isHidden)
      XCTAssertTrue(coordinator.privacy.isOpaque)
      XCTAssertEqual(coordinator.privacy.frame, mounted.scene.coordinateSpace.bounds)
      XCTAssertTrue(mounted.window.accessibilityElementsHidden)
      XCTAssertFalse(mounted.window.isUserInteractionEnabled)
      XCTAssertFalse(coordinator.privacy.isKeyWindow)
      XCTAssertTrue(mounted.scene.windows.first { $0.isKeyWindow } === key)
      XCTAssertEqual(coordinator.presentationObservation.revision, initialObservation)
      mounted.send(UIScene.didActivateNotification)
      // No layout/appearance invocation, sleep or input between these events.
      XCTAssertTrue(coordinator.privacy.isHidden)
      XCTAssertTrue(mounted.container.children.first === content)
      XCTAssertEqual(mounted.fixture.content.reads, 1)
      // A second switch before the queued update publishes only the latest admission.
      mounted.send(UIScene.willDeactivateNotification)
      XCTAssertFalse(coordinator.privacy.isHidden)
      mounted.send(UIScene.didActivateNotification)
      XCTAssertTrue(coordinator.privacy.isHidden)
      XCTAssertEqual(coordinator.presentationObservation.revision, initialObservation)
      let result = await XCTWaiter().fulfillment(of: [acknowledged], timeout: 5)
      XCTAssertEqual(result, .completed)
      let acknowledgedObservation = coordinator.presentationObservation.revision
      XCTAssertNotEqual(acknowledgedObservation, initialObservation)
      coordinator.reconcile()
      XCTAssertEqual(coordinator.presentationObservation.revision, acknowledgedObservation)
      withExtendedLifetime(observation) {}
    }

    func testMalformedSettingsKeepsExplicitRetryAvailableWithoutInventingProtectedDataLoss()
      async throws
    {
      let mounted = try Mounted(self, malformedSettings: true)
      await mounted.fixture.store.startRestorationIfNeeded().value
      let coordinator = try mounted.coordinator
      let ready = await appeared(coordinator.safe)
      XCTAssertTrue(ready)
      XCTAssertEqual(mounted.fixture.access.phase, .blocked)
      XCTAssertFalse(mounted.fixture.access.isWaitingForProtectedData)
      XCTAssertTrue(coordinator.privacy.isUserInteractionEnabled)
      XCTAssertEqual(mounted.fixture.content.reads, 0)
      XCTAssertThrowsError(try mounted.fixture.settings.read()) { error in
        XCTAssertEqual(error as? AppLockPreferencesError, .invalidSettings)
      }
      // Only this fixture repairs its deliberately corrupt leaf; production writes refuse it.
      try FileManager.default.removeItem(
        at: mounted.fixture.root.appendingPathComponent("settings/AppLock/settings.json"))
      try mounted.fixture.settings.write(AppLockPreferences())
      let restored = expectation(description: "Explicit safe Retry rechecks repaired settings")
      var announced = false
      let observer = mounted.fixture.store.objectWillChange.sink {
        if mounted.fixture.store.contentIsReady && !announced {
          announced = true
          restored.fulfill()
        }
      }
      coordinator.performAction(from: coordinator.safe, action: .retry)
      let result = await XCTWaiter().fulfillment(of: [restored], timeout: 5)
      XCTAssertEqual(result, .completed)
      XCTAssertTrue(mounted.fixture.store.contentIsReady)
      XCTAssertEqual(mounted.fixture.content.reads, 1)
      withExtendedLifetime(observer) {}
    }

    func testFullWindowOwnedModalReturnKeepsSameDefaultOffGraphAndRejectsStaleEpoch()
      async throws
    {
      let mounted = try Mounted(self)
      let coordinator = try await open(mounted)
      let oldHost = try XCTUnwrap(
        mounted.container.children.first as? AppLockSceneHost.HostingRoot)
      let modal = UIViewController()
      modal.modalPresentationStyle = .fullScreen
      modal.view.backgroundColor = .systemBlue
      let shown = expectation(description: "Owned full-screen modal actually appeared")
      mounted.container.present(modal, animated: false) { shown.fulfill() }
      let presented = await XCTWaiter().fulfillment(of: [shown], timeout: 5)
      XCTAssertEqual(presented, .completed)
      XCTAssertTrue(modal.viewIfLoaded?.window === mounted.window)
      XCTAssertFalse(oldHost.appeared)
      XCTAssertNil(oldHost.viewIfLoaded?.window)
      mounted.send(UIScene.willDeactivateNotification)
      XCTAssertFalse(coordinator.privacy.isHidden)
      mounted.send(UIScene.didActivateNotification)
      XCTAssertTrue(coordinator.privacy.isHidden)
      XCTAssertTrue(mounted.container.children.first === oldHost)
      XCTAssertNotNil(modal.presentingViewController)
      XCTAssertEqual(mounted.fixture.content.reads, 1)
      mounted.fixture.access.lock()
      mounted.send(UIScene.didActivateNotification)
      XCTAssertFalse(coordinator.privacy.isHidden)
      XCTAssertTrue(mounted.window.accessibilityElementsHidden)
      let dismissed = expectation(description: "Owned modal dismissed for test cleanup")
      modal.dismiss(animated: false) { dismissed.fulfill() }
      let detached = await XCTWaiter().fulfillment(of: [dismissed], timeout: 5)
      XCTAssertEqual(detached, .completed)
    }

    func testOwnedPartialPageSheetRequiresCurrentVisibleAttachedAdmittedRoot() async throws {
      let mounted = try Mounted(self)
      let coordinator = try await open(mounted)
      let host = try XCTUnwrap(
        mounted.container.children.first as? AppLockSceneHost.HostingRoot)
      let admission = try mounted.fixture.access.captureAdmission()
      let epoch = mounted.fixture.access.presentationIdentity
      let modal = UIViewController()
      modal.modalPresentationStyle = .pageSheet
      modal.view.backgroundColor = .systemBlue
      let sheet = try XCTUnwrap(modal.sheetPresentationController)
      sheet.detents = [.medium()]
      sheet.selectedDetentIdentifier = .medium
      let shown = expectation(description: "Owned medium page sheet actually presented")
      mounted.container.present(modal, animated: false) { shown.fulfill() }
      defer {
        if modal.presentingViewController != nil { modal.dismiss(animated: false) }
      }
      let presented = await XCTWaiter().fulfillment(of: [shown], timeout: 5)

      @MainActor
      func record(_ stage: String, target: UIWindow) -> AppLockModalVisibility.Assessment {
        let assessment = AppLockModalVisibility.assess(
          in: mounted.container, containing: host, window: target, completed: nil)
        let outcome: String
        switch assessment {
        case .visible: outcome = "visible"
        case .partial: outcome = "partial"
        case .noModal: outcome = "no-modal"
        case .retainedNavigation: outcome = "retained-navigation"
        case .transitioning(_, _): outcome = "transitioning"
        case .unavailable(let stage): outcome = "unavailable:\(stage.rawValue)"
        }
        func geometry(_ view: UIView) -> String {
          guard view.window === mounted.window else { return "detached" }
          let frame = view.convert(view.bounds, to: mounted.window)
          guard [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite) else {
            return "non-finite"
          }
          return String(describing: frame)
        }
        let rootVisible = AppLockModalVisibility.hasVisibleAncestry(host.view, to: mounted.window)
        let evidence = XCTAttachment(
          string: """
            stage=\(stage) assessment=\(outcome) targetOwned=\(target === mounted.window)
            currentEpoch=\(mounted.fixture.access.presentationIdentity == epoch)
            controllerReady=\(mounted.fixture.access.contentIsReady)
            storeReady=\(mounted.fixture.store.contentIsReady)
            rootAppeared=\(host.appeared) rootAttached=\(host.viewIfLoaded?.window === mounted.window)
            rootContained=\(host.parent === mounted.container) rootFrame=\(geometry(host.view))
            rootVisiblyAttached=\(rootVisible)
            modalAttached=\(modal.viewIfLoaded?.window === mounted.window)
            modalFrame=\(geometry(modal.view))
            modalPresenterOwned=\(modal.presentingViewController === mounted.container)
            presenterLinksModal=\(mounted.container.presentedViewController === modal)
            rootTransition=\(host.transitionCoordinator != nil)
            modalTransition=\(modal.transitionCoordinator != nil)
            modalPresenting=\(modal.isBeingPresented) modalDismissing=\(modal.isBeingDismissed)
            mediumSelected=\(sheet.selectedDetentIdentifier == .medium)
            windowBounds=\(mounted.window.bounds) coverVisible=\(!coordinator.privacy.isHidden)
            """)
        evidence.name = "app-lock-partial-page-sheet-\(stage)-synthetic-native-facts"
        evidence.lifetime = .keepAlways
        add(evidence)
        return assessment
      }

      let stable = record("stable-owned", target: mounted.window)
      XCTAssertEqual(presented, .completed)
      XCTAssertTrue(mounted.window.rootViewController === mounted.container)
      XCTAssertTrue(host.parent === mounted.container)
      XCTAssertTrue(host.appeared)
      XCTAssertTrue(host.viewIfLoaded?.window === mounted.window)
      XCTAssertEqual(mounted.fixture.access.presentationIdentity, epoch)
      XCTAssertTrue(mounted.fixture.access.accepts(admission))
      XCTAssertTrue(mounted.fixture.store.contentIsReady)
      XCTAssertTrue(modal.presentingViewController === mounted.container)
      XCTAssertTrue(mounted.container.presentedViewController === modal)
      XCTAssertTrue(modal.parent == nil)
      XCTAssertTrue(modal.viewIfLoaded?.window === mounted.window)
      XCTAssertEqual(sheet.selectedDetentIdentifier, .medium)
      XCTAssertTrue(mounted.container.transitionCoordinator == nil)
      XCTAssertTrue(host.transitionCoordinator == nil)
      XCTAssertTrue(modal.transitionCoordinator == nil)
      XCTAssertFalse(modal.isBeingPresented)
      XCTAssertFalse(modal.isBeingDismissed)
      let rootFrame = host.view.convert(host.view.bounds, to: mounted.window)
      XCTAssertTrue(
        [rootFrame.minX, rootFrame.minY, rootFrame.width, rootFrame.height].allSatisfy(\.isFinite))
      let frame = modal.view.convert(modal.view.bounds, to: mounted.window)
      XCTAssertTrue([frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite))
      XCTAssertFalse(frame.isEmpty)
      XCTAssertTrue(mounted.window.bounds.contains(frame))
      XCTAssertNotEqual(frame, mounted.window.bounds)
      XCTAssertEqual(rootFrame, mounted.window.bounds)
      guard case .partial = stable else {
        XCTFail("The settled owned medium sheet must have a distinct partial assessment.")
        return
      }
      XCTAssertTrue(coordinator.privacy.isHidden)

      let foreign = UIWindow(windowScene: mounted.scene)
      guard case .unavailable(let stage) = record("wrong-window", target: foreign) else {
        XCTFail("A foreign target window cannot acknowledge this presentation.")
        return
      }
      XCTAssertEqual(stage, .leafAttachment)
      let parent = try XCTUnwrap(host.view.superview)
      let savedFrame = host.view.frame
      let savedAlpha = host.view.alpha
      let savedParentHidden = parent.isHidden
      defer {
        parent.isHidden = savedParentHidden
        host.view.alpha = savedAlpha
        if host.parent === mounted.container, host.view.superview == nil {
          parent.addSubview(host.view)
          host.view.frame = savedFrame
        }
      }
      // An attached full frame is insufficient if the presenting root is not visible.
      parent.isHidden = true
      coordinator.reconcile()
      _ = record("hidden-root-ancestor", target: mounted.window)
      XCTAssertFalse(coordinator.privacy.isHidden)
      parent.isHidden = savedParentHidden
      host.view.alpha = 0
      coordinator.reconcile()
      guard case .partial = record("transparent-root", target: mounted.window) else {
        XCTFail("A transparent root must not hide the owned partial modal from assessment.")
        return
      }
      XCTAssertFalse(coordinator.privacy.isHidden)
      host.view.alpha = savedAlpha
      coordinator.reconcile()
      XCTAssertTrue(coordinator.privacy.isHidden)

      host.view.removeFromSuperview()
      let detached = record("detached-root", target: mounted.window)
      guard case .partial = detached else {
        XCTFail("The detach check requires the owned partial modal to remain attached.")
        return
      }
      XCTAssertTrue(modal.viewIfLoaded?.window === mounted.window)
      // Deliberate fault evaluation; do not supply a fake native appearance acknowledgement.
      coordinator.reconcile()
      _ = record("detached-root-evaluated", target: mounted.window)
      XCTAssertTrue(host.parent === mounted.container)
      XCTAssertNil(host.viewIfLoaded?.window)
      XCTAssertTrue(mounted.fixture.access.accepts(admission))
      XCTAssertFalse(coordinator.privacy.isHidden)
      XCTAssertTrue(mounted.window.accessibilityElementsHidden)
      parent.addSubview(host.view)
      host.view.frame = savedFrame
      coordinator.reconcile()
      _ = record("restored-root", target: mounted.window)
      XCTAssertTrue(coordinator.privacy.isHidden)

      let dismissed = expectation(description: "Owned page sheet actually dismissed")
      modal.dismiss(animated: false) { dismissed.fulfill() }
      let closed = await XCTWaiter().fulfillment(of: [dismissed], timeout: 5)
      let withoutModal = record("dismissed-owned", target: mounted.window)
      XCTAssertEqual(closed, .completed)
      XCTAssertTrue(host.viewIfLoaded?.window === mounted.window)
      guard case .noModal = withoutModal else {
        XCTFail("Actual dismissal must return to the same admitted root.")
        return
      }
      XCTAssertTrue(coordinator.privacy.isHidden)
      mounted.fixture.access.lock()
      XCTAssertFalse(mounted.fixture.access.accepts(admission))
      XCTAssertFalse(coordinator.privacy.isHidden)
    }

    func testModalRejectionStagesRetainContainmentAndUncoordinatedTransitionDenial() {
      let root = UIViewController()
      let unrelated = UIViewController()
      let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 667))
      let scope = AppLockModalVisibility.assess(
        in: root, containing: unrelated, window: window, completed: nil)
      guard case .unavailable(let scopeStage) = scope else {
        XCTFail("An unrelated controller must still be refused")
        return
      }
      XCTAssertEqual(scopeStage, .initialContainment)
      let modal = NewTransitionFlagModal()
      root.addChild(modal)
      modal.didMove(toParent: root)
      defer {
        modal.willMove(toParent: nil)
        modal.removeFromParent()
      }
      modal.reportsNewPresentation = true
      XCTAssertTrue(modal.transitionCoordinator == nil)
      let transition = AppLockModalVisibility.assess(
        in: root, containing: modal, window: window, completed: nil)
      guard case .unavailable(let transitionStage) = transition else {
        XCTFail("An uncoordinated presentation flag must still be refused")
        return
      }
      XCTAssertEqual(transitionStage, .uncoordinatedTransition)
      modal.reportsNewPresentation = false
      guard
        case .noModal = AppLockModalVisibility.assess(
          in: root, containing: modal, window: window, completed: nil)
      else {
        XCTFail("Clearing that flag must restore the original no-modal classification")
        return
      }
    }

    func testCurrentNativeBoundsAreRecheckedBeforeSameHostUncover() async throws {
      let mounted = try Mounted(self)
      let coordinator = try await open(mounted)
      let content = try XCTUnwrap(mounted.container.children.first)
      let correct = content.view.frame
      content.view.frame.size.height = correct.height - 1
      coordinator.reconcile()
      XCTAssertFalse(coordinator.privacy.isHidden)
      XCTAssertTrue(mounted.window.accessibilityElementsHidden)
      content.view.frame = correct
      coordinator.reconcile()
      XCTAssertTrue(coordinator.privacy.isHidden)
    }

    func testOwnedNavigationStaysVisibleOnlyWhileTheAdmittedHostIsAttachedAndActive() async throws {
      let mounted = try Mounted(self)
      let coordinator = try await open(mounted)
      let host = try XCTUnwrap(
        mounted.container.children.compactMap { $0 as? AppLockSceneHost.HostingRoot }.first)
      let parentView = try XCTUnwrap(host.view.superview)
      let hostFrame = host.view.frame
      let start = UIViewController()
      start.view.backgroundColor = .systemBackground
      let navigation = UINavigationController(rootViewController: start)
      host.addChild(navigation)
      navigation.view.frame = host.view.bounds
      host.view.addSubview(navigation.view)
      navigation.didMove(toParent: host)
      defer {
        navigation.willMove(toParent: nil)
        navigation.view.removeFromSuperview()
        navigation.removeFromParent()
      }
      host.view.layoutIfNeeded()

      let next = UIViewController()
      next.view.backgroundColor = .systemBackground
      navigation.pushViewController(next, animated: true)
      let transition = try XCTUnwrap(navigation.transitionCoordinator)
      let finished = expectation(description: "App-owned navigation completes")
      transition.animate(alongsideTransition: nil) { _ in finished.fulfill() }
      guard
        case .retainedNavigation = AppLockModalVisibility.assess(
          in: mounted.container, containing: host, window: mounted.window, completed: nil)
      else {
        XCTFail("A real push wholly inside the admitted host must be classified as owned.")
        return
      }
      coordinator.reconcile()
      XCTAssertTrue(coordinator.privacy.isHidden)
      XCTAssertFalse(mounted.window.accessibilityElementsHidden)

      host.view.removeFromSuperview()
      coordinator.reconcile()
      XCTAssertFalse(coordinator.privacy.isHidden)
      XCTAssertTrue(mounted.window.accessibilityElementsHidden)
      parentView.addSubview(host.view)
      host.view.frame = hostFrame

      mounted.send(UIScene.willDeactivateNotification)
      XCTAssertFalse(coordinator.privacy.isHidden)
      XCTAssertTrue(mounted.window.accessibilityElementsHidden)
      let finishedNormally = await XCTWaiter().fulfillment(of: [finished], timeout: 5)
      XCTAssertEqual(finishedNormally, .completed)
      XCTAssertFalse(coordinator.privacy.isHidden)
      mounted.send(UIScene.didActivateNotification)
      XCTAssertTrue(coordinator.privacy.isHidden)
    }

    func testAnimatedBackInsideAdmittedNavigationKeepsContentVisible() async throws {
      let mounted = try Mounted(self)
      let coordinator = try await open(mounted)
      let host = try XCTUnwrap(
        mounted.container.children.compactMap { $0 as? AppLockSceneHost.HostingRoot }.first)
      let start = UIViewController()
      let next = UIViewController()
      let navigation = UINavigationController(rootViewController: start)
      navigation.pushViewController(next, animated: false)
      host.addChild(navigation)
      navigation.view.frame = host.view.bounds
      host.view.addSubview(navigation.view)
      navigation.didMove(toParent: host)
      defer {
        navigation.willMove(toParent: nil)
        navigation.view.removeFromSuperview()
        navigation.removeFromParent()
      }
      host.view.layoutIfNeeded()
      coordinator.reconcile()
      XCTAssertTrue(coordinator.privacy.isHidden)
      let cleared = AppLockModalVisibility.NavigationHistory()
      guard
        case .noModal = AppLockModalVisibility.assess(
          in: mounted.container, containing: host, window: mounted.window, completed: nil,
          navigationHistory: cleared)
      else { return XCTFail("Expected the admitted stack at rest.") }
      cleared.clear()
      XCTAssertTrue(navigation.popViewController(animated: true) === next)
      let transition = try XCTUnwrap(navigation.transitionCoordinator)
      XCTAssertTrue(transition.viewController(forKey: .from) === next)
      XCTAssertTrue(transition.viewController(forKey: .to) === start)
      let finished = expectation(description: "Native Back transition completed")
      let sampled = expectation(description: "Content visible during Back")
      transition.animate(alongsideTransition: nil) { _ in finished.fulfill() }
      DispatchQueue.main.async {
        let context = transition
        XCTAssertTrue(navigation.transitionCoordinator != nil)
        coordinator.reconcile()
        let flags = [
          next.parent === navigation, navigation.children.contains { $0 === next },
          next.isMovingFromParent, next.viewIfLoaded?.window === mounted.window,
          next.viewIfLoaded?.isDescendant(of: context.containerView) == true,
          start.parent === navigation, navigation.topViewController === start,
          context.containerView.isDescendant(of: navigation.view),
          context.containerView.window === mounted.window, context.presentationStyle == .none,
        ]
        // The parent pointer can lag behind UIKit's authoritative child list.
        let removed = !navigation.children.contains { $0 === next }
        XCTAssertTrue(removed, "The regression must exercise the departed source.")
        XCTAssertTrue(next.viewIfLoaded?.isDescendant(of: context.containerView) == true)
        if removed {
          let result = AppLockModalVisibility.assess(
            in: mounted.container, containing: host, window: mounted.window, completed: nil,
            navigationHistory: cleared)
          switch result {
          case .transitioning, .unavailable: break
          default: XCTFail("A detached source without prior ownership must still be covered.")
          }
        }
        XCTAssertTrue(coordinator.privacy.isHidden, "Back containment and attachment: \(flags)")
        XCTAssertFalse(mounted.window.accessibilityElementsHidden)
        sampled.fulfill()
      }
      let result = await XCTWaiter().fulfillment(of: [sampled, finished], timeout: 5)
      XCTAssertEqual(result, .completed)
      coordinator.reconcile()
      XCTAssertTrue(coordinator.privacy.isHidden)
      XCTAssertTrue(navigation.topViewController === start)
      mounted.send(UIScene.willDeactivateNotification)
      XCTAssertFalse(coordinator.privacy.isHidden)
      XCTAssertTrue(mounted.window.accessibilityElementsHidden)
    }

    func testReturnDuringRealModalTransitionUsesItsCompletionWithoutAQueuedLayoutRetry()
      async throws
    {
      let mounted = try Mounted(self)
      let coordinator = try await open(mounted)
      let modal = UIViewController()
      modal.modalPresentationStyle = .fullScreen
      modal.view.backgroundColor = .systemBlue
      let shown = expectation(description: "Real animated modal transition completed")
      mounted.container.present(modal, animated: true) { shown.fulfill() }
      XCTAssertTrue(modal.isBeingPresented || modal.transitionCoordinator != nil)
      mounted.send(UIScene.willDeactivateNotification)
      mounted.send(UIScene.didActivateNotification)
      XCTAssertFalse(coordinator.privacy.isHidden)
      let result = await XCTWaiter().fulfillment(of: [shown], timeout: 5)
      XCTAssertEqual(result, .completed)
      XCTAssertTrue(coordinator.privacy.isHidden)
      XCTAssertTrue(modal.viewIfLoaded?.window === mounted.window)
      let dismissed = expectation(description: "Transition fixture modal dismissed")
      modal.dismiss(animated: false) { dismissed.fulfill() }
      let detached = await XCTWaiter().fulfillment(of: [dismissed], timeout: 5)
      XCTAssertEqual(detached, .completed)
    }

    func testCompletedReceiptDoesNotSuppressANewUncoordinatedTransitionFlag() async throws {
      let mounted = try Mounted(self)
      _ = try await open(mounted)
      let content = try XCTUnwrap(mounted.container.children.first)
      let modal = NewTransitionFlagModal()
      modal.modalPresentationStyle = .fullScreen
      modal.view.backgroundColor = .systemBlue
      let shown = expectation(description: "Modal with previous actual transition appeared")
      mounted.container.present(modal, animated: true) { shown.fulfill() }
      let previous = try XCTUnwrap(modal.transitionCoordinator)
      let result = await XCTWaiter().fulfillment(of: [shown], timeout: 5)
      XCTAssertEqual(result, .completed)
      XCTAssertNil(modal.transitionCoordinator)
      modal.reportsNewPresentation = true
      let assessment = AppLockModalVisibility.assess(
        in: mounted.container, containing: content, window: mounted.window,
        completed: .init(coordinator: previous, subjects: [ObjectIdentifier(modal)]))
      guard case .unavailable = assessment else {
        XCTFail("Old completed receipt cannot authorize a later uncoordinated transition")
        return
      }
      modal.reportsNewPresentation = false
      let dismissed = expectation(description: "Flag fixture modal dismissed")
      modal.dismiss(animated: false) { dismissed.fulfill() }
      let detached = await XCTWaiter().fulfillment(of: [dismissed], timeout: 5)
      XCTAssertEqual(detached, .completed)
    }

    func testIncompleteDismissalRechecksTheOldGraphBeforeReadmission() async throws {
      try await checkIncompleteDismissal(deliverEarly: true)
    }

    func testIgnoredDismissalRetriesOnlyWhileOldPresentationIsStillAttached() async throws {
      try await checkIncompleteDismissal(deliverEarly: false)
    }

    private func checkIncompleteDismissal(deliverEarly: Bool) async throws {
      let held = expectation(description: "The second dismissal actually removed the modal")
      let mounted = try Mounted(self, enabled: true, heldDismissal: held)
      let root = try XCTUnwrap(mounted.heldRoot)
      root.failFirstDismissal = deliverEarly
      await mounted.fixture.store.startRestorationIfNeeded().value
      let coordinator = try mounted.coordinator
      let initial = await appeared(coordinator.safe)
      XCTAssertTrue(initial)
      coordinator.performAction(from: coordinator.safe, action: .unlock)
      try mounted.fixture.succeed()
      await mounted.fixture.access.waitForReadmission()
      let old = try XCTUnwrap(mounted.container.children.first as? AppLockSceneHost.HostingRoot)
      let didAppear = await appeared(old)
      XCTAssertTrue(didAppear)
      let permit = try mounted.fixture.access.captureAdmission()
      let modal = UIViewController()
      modal.modalPresentationStyle = .fullScreen
      let shown = expectation(description: "The old modal is visible")
      mounted.container.present(modal, animated: false) { shown.fulfill() }
      let result = await XCTWaiter().fulfillment(of: [shown], timeout: 5)
      XCTAssertEqual(result, .completed)
      root.onFailedDismissal = {
        XCTAssertFalse(coordinator.privacy.isHidden)
        XCTAssertTrue(mounted.window.accessibilityElementsHidden)
        XCTAssertTrue(old.parent === mounted.container)
        XCTAssertNotNil(modal.viewIfLoaded?.window)
        XCTAssertFalse(mounted.fixture.access.accepts(permit))
      }
      defer { root.onFailedDismissal = nil }
      mounted.fixture.access.lock()
      let safe = await appeared(coordinator.safe)
      XCTAssertTrue(safe)
      coordinator.performAction(from: coordinator.safe, action: .unlock)
      try mounted.fixture.succeed()
      await mounted.fixture.access.waitForReadmission()
      let retried = await XCTWaiter().fulfillment(of: [held], timeout: 5)
      XCTAssertEqual(retried, .completed)
      XCTAssertEqual(root.dismissals, 2)
      XCTAssertFalse(coordinator.privacy.isHidden)
      root.deliverCompletion()
      let fresh = try XCTUnwrap(mounted.container.children.first as? AppLockSceneHost.HostingRoot)
      let visible = await appeared(fresh)
      XCTAssertTrue(visible)
      XCTAssertFalse(fresh === old)
      XCTAssertNil(old.parent)
      XCTAssertNil(modal.viewIfLoaded?.window)
      XCTAssertTrue(coordinator.privacy.isHidden)
    }

    func testSecondSealKeepsOneOldHostRetirementAndOnlyCurrentEpochCanUncover() async throws {
      let held = expectation(description: "UIKit dismissed old modal; delivery is held")
      let mounted = try Mounted(self, enabled: true, heldDismissal: held)
      await mounted.fixture.store.startRestorationIfNeeded().value
      let coordinator = try mounted.coordinator
      let ready = await appeared(coordinator.safe)
      XCTAssertTrue(ready)
      coordinator.performAction(from: coordinator.safe, action: .unlock)
      try mounted.fixture.succeed()
      await mounted.fixture.access.waitForReadmission()
      let old = try XCTUnwrap(mounted.container.children.first as? AppLockSceneHost.HostingRoot)
      let oldAppeared = await appeared(old)
      XCTAssertTrue(oldAppeared)
      let oldPermit = try mounted.fixture.access.captureAdmission()
      let modal = UIViewController()
      modal.modalPresentationStyle = .fullScreen
      modal.view.backgroundColor = .systemBlue
      let shown = expectation(description: "Old graph's owned modal appeared")
      mounted.container.present(modal, animated: false) { shown.fulfill() }
      let displayed = await XCTWaiter().fulfillment(of: [shown], timeout: 5)
      XCTAssertEqual(displayed, .completed)
      mounted.fixture.access.lock()
      let firstSafe = await appeared(coordinator.safe)
      XCTAssertTrue(firstSafe)
      coordinator.performAction(from: coordinator.safe, action: .unlock)
      try mounted.fixture.succeed()
      await mounted.fixture.access.waitForReadmission()
      let dismissed = await XCTWaiter().fulfillment(of: [held], timeout: 5)
      XCTAssertEqual(dismissed, .completed)
      mounted.fixture.access.lock()
      let secondSafe = await appeared(coordinator.safe)
      XCTAssertTrue(secondSafe)
      XCTAssertFalse(coordinator.privacy.isHidden)
      coordinator.performAction(from: coordinator.safe, action: .unlock)
      try mounted.fixture.succeed()
      await mounted.fixture.access.waitForReadmission()
      XCTAssertEqual(mounted.heldRoot?.dismissals, 1)
      XCTAssertFalse(coordinator.privacy.isHidden)
      mounted.heldRoot?.deliverCompletion()
      let fresh = try XCTUnwrap(mounted.container.children.first as? AppLockSceneHost.HostingRoot)
      let freshAppeared = await appeared(fresh)
      XCTAssertTrue(freshAppeared)
      XCTAssertFalse(fresh === old)
      XCTAssertNil(old.parent)
      XCTAssertFalse(mounted.fixture.access.accepts(oldPermit))
      XCTAssertTrue(coordinator.privacy.isHidden)
      XCTAssertEqual(mounted.heldRoot?.dismissals, 1)
    }

    private static func findContainer(in root: UIViewController) -> AppLockSceneHost.Container? {
      if let container = root as? AppLockSceneHost.Container { return container }
      for child in root.children {
        if let container = findContainer(in: child) { return container }
      }
      return nil
    }

    func testActualSwiftUIRootWrapperFillsWindowBeforeProtectedUncover() async throws {
      let h = try AppLockHostedHarness(self)
      h.access.unregisterScene(h.scene, at: ProcessInfo.processInfo.systemUptime)
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previous = scene.windows.first { $0.isKeyWindow }
      let owner = AppLockSceneHost.Owner()
      let outer = AppLockSceneHost.HostingRoot(
        rootView: AnyView(
          AppLockRootView(store: h.store, owner: owner, preferredScheme: .light).ignoresSafeArea()))
      let window = UIWindow(windowScene: scene)
      window.rootViewController = outer
      window.makeKeyAndVisible()
      addTeardownBlock {
        await MainActor.run {
          let container = Self.findContainer(in: outer)
          container?.coordinator?.dispose()
          window.isHidden = true
          window.rootViewController = nil
          container?.coordinator?.reconcile()
          previous?.makeKey()
          withExtendedLifetime(owner) {}
        }
      }
      let outerAppeared = await appeared(outer)
      XCTAssertTrue(outerAppeared)
      await h.store.startRestorationIfNeeded().value
      let container = try XCTUnwrap(Self.findContainer(in: outer))
      let coordinator = try XCTUnwrap(container.coordinator)
      let content = try XCTUnwrap(container.children.first as? AppLockSceneHost.HostingRoot)
      let contentAppeared = await appeared(content)
      XCTAssertTrue(contentAppeared)
      XCTAssertEqual(container.view.convert(container.view.bounds, to: window), window.bounds)
      XCTAssertEqual(content.view.convert(content.view.bounds, to: window), window.bounds)
      XCTAssertTrue(coordinator.privacy.isHidden)
      XCTAssertEqual(h.content.reads, 1)
    }

    func testReplacedSafeHostCannotReplayItsActionOrAcknowledgeNewControls() async throws {
      let mounted = try Mounted(self, enabled: true)
      await mounted.fixture.store.startRestorationIfNeeded().value
      let coordinator = try mounted.coordinator
      let firstAppeared = await appeared(coordinator.safe)
      XCTAssertTrue(firstAppeared)
      let old = coordinator.safe
      coordinator.performAction(from: old, action: .unlock)
      XCTAssertEqual(mounted.fixture.authentication.contexts.count, 1)
      XCTAssertFalse(old === coordinator.safe)
      old.changed?()
      coordinator.performAction(from: old, action: .unlock)
      coordinator.performAction(from: old, action: .reconcile)
      XCTAssertEqual(mounted.fixture.authentication.contexts.count, 1)
      try XCTUnwrap(mounted.fixture.authentication.contexts.last?.reply)(.failure(.cancelled))
      coordinator.performAction(from: old, action: .unlock)
      XCTAssertEqual(mounted.fixture.authentication.contexts.count, 1)
      let currentAppeared = await appeared(coordinator.safe)
      XCTAssertTrue(currentAppeared)
      coordinator.performAction(from: coordinator.safe, action: .unlock)
      XCTAssertEqual(mounted.fixture.authentication.contexts.count, 2)
    }

    func testColdEnabledSafeUnlockUsesCurrentSceneAndNeverNeedsContentReadiness() async throws {
      let mounted = try Mounted(self, enabled: true)
      await mounted.fixture.store.startRestorationIfNeeded().value
      let coordinator = try mounted.coordinator
      let safeAppeared = await appeared(coordinator.safe)
      XCTAssertTrue(safeAppeared)
      XCTAssertTrue(mounted.container.children.isEmpty)
      XCTAssertEqual(mounted.fixture.content.reads, 0)
      XCTAssertFalse(coordinator.privacy.isHidden)
      XCTAssertTrue(coordinator.privacy.isUserInteractionEnabled)
      coordinator.performAction(from: coordinator.safe, action: .unlock)
      XCTAssertEqual(mounted.fixture.authentication.contexts.count, 1)
      XCTAssertEqual(mounted.fixture.access.phase, .authenticating)
      XCTAssertEqual(mounted.fixture.content.reads, 0)
      try mounted.fixture.succeed()
      await mounted.fixture.access.waitForReadmission()
      let host = try XCTUnwrap(mounted.container.children.first as? AppLockSceneHost.HostingRoot)
      let didAppear = await appeared(host)
      XCTAssertTrue(didAppear)
      XCTAssertTrue(mounted.fixture.store.contentIsReady)
      XCTAssertTrue(coordinator.privacy.isHidden)
      XCTAssertEqual(mounted.fixture.content.reads, 1)
    }

    func testOldLayoutCallbackCannotUncoverAfterTrueSealAndSafeSurfaceRemainsUsable()
      async throws
    {
      let mounted = try Mounted(self, enabled: true)
      await mounted.fixture.store.startRestorationIfNeeded().value
      let coordinator = try mounted.coordinator
      let safeAppeared = await appeared(coordinator.safe)
      XCTAssertTrue(safeAppeared)
      coordinator.performAction(from: coordinator.safe, action: .unlock)
      try mounted.fixture.succeed()
      await mounted.fixture.access.waitForReadmission()
      let old = try XCTUnwrap(mounted.container.children.first as? AppLockSceneHost.HostingRoot)
      let didAppear = await appeared(old)
      XCTAssertTrue(didAppear)
      let permit = try mounted.fixture.access.captureAdmission()
      mounted.fixture.access.lock()
      old.changed?()
      let lockedAppeared = await appeared(coordinator.safe)
      XCTAssertTrue(lockedAppeared)
      XCTAssertFalse(coordinator.privacy.isHidden)
      XCTAssertTrue(mounted.window.accessibilityElementsHidden)
      XCTAssertFalse(mounted.fixture.access.accepts(permit))
      XCTAssertTrue(coordinator.privacy.isUserInteractionEnabled)
      coordinator.performAction(from: coordinator.safe, action: .unlock)
      XCTAssertEqual(mounted.fixture.authentication.contexts.count, 2)
      XCTAssertEqual(mounted.fixture.access.phase, .authenticating)
    }

    func testReadyNotificationBeforeStorePublicationDoesNotUncover() async throws {
      let mounted = try Mounted(self, enabled: true)
      await mounted.fixture.store.startRestorationIfNeeded().value
      let coordinator = try mounted.coordinator
      let safeAppeared = await appeared(coordinator.safe)
      XCTAssertTrue(safeAppeared)
      var checked = false
      let observer = mounted.fixture.access.objectWillChange.sink {
        if mounted.fixture.access.phase == .ready && !mounted.fixture.store.contentIsReady {
          checked = true
          coordinator.reconcile()
          XCTAssertFalse(coordinator.privacy.isHidden)
        }
      }
      coordinator.performAction(from: coordinator.safe, action: .unlock)
      try mounted.fixture.succeed()
      await mounted.fixture.access.waitForReadmission()
      XCTAssertTrue(checked)
      withExtendedLifetime(observer) {}
    }

    func testLiveDisposalRetainsCoverUntilOwnedWindowActuallyDetaches() async throws {
      let mounted = try Mounted(self)
      let coordinator = try await open(mounted)
      let presented = UIViewController()
      presented.view.backgroundColor = .systemBlue
      let shown = expectation(description: "App-owned modal appeared")
      mounted.container.present(presented, animated: false) { shown.fulfill() }
      let result = await XCTWaiter().fulfillment(of: [shown], timeout: 5)
      XCTAssertEqual(result, .completed)
      coordinator.dispose()
      XCTAssertFalse(coordinator.privacy.isHidden)
      XCTAssertTrue(mounted.window.accessibilityElementsHidden)
      XCTAssertNotNil(presented.viewIfLoaded?.window)
      XCTAssertFalse(coordinator.privacy.isHidden)
      let dismissed = expectation(description: "Owned modal actually detached")
      presented.dismiss(animated: false) { dismissed.fulfill() }
      let dismissal = await XCTWaiter().fulfillment(of: [dismissed], timeout: 5)
      XCTAssertEqual(dismissal, .completed)
      let coverHidden = XCTNSNotificationExpectation(
        name: UIWindow.didBecomeHiddenNotification, object: coordinator.privacy)
      mounted.window.isHidden = true
      mounted.window.rootViewController = nil
      let released = await XCTWaiter().fulfillment(of: [coverHidden], timeout: 5)
      XCTAssertEqual(released, .completed)
      XCTAssertTrue(coordinator.privacy.isHidden)
      XCTAssertNil(coordinator.privacy.rootViewController)
    }

    func testSafeSurfaceStaysInteractiveWhileCancelledOwnedWorkStillDrains() async throws {
      let mounted = try Mounted(self, enabled: true)
      await mounted.fixture.store.startRestorationIfNeeded().value
      let coordinator = try mounted.coordinator
      let safeAppeared = await appeared(coordinator.safe)
      XCTAssertTrue(safeAppeared)
      coordinator.performAction(from: coordinator.safe, action: .unlock)
      try mounted.fixture.succeed()
      await mounted.fixture.access.waitForReadmission()
      let started = expectation(description: "Owned work entered")
      let held = AppLockHeldOperation(started)
      let operation = Task { @MainActor in
        do { _ = try await mounted.fixture.store.network { await held.wait() } } catch {}
      }
      let entered = await XCTWaiter().fulfillment(of: [started], timeout: 3)
      XCTAssertEqual(entered, .completed)
      mounted.fixture.access.lock()
      let lockedAppeared = await appeared(coordinator.safe)
      XCTAssertTrue(lockedAppeared)
      XCTAssertTrue(coordinator.privacy.isUserInteractionEnabled)
      coordinator.performAction(from: coordinator.safe, action: .unlock)
      XCTAssertEqual(mounted.fixture.access.phase, .authenticating)
      try mounted.fixture.succeed()
      let joining = expectation(description: "Readmission is joining old work")
      var announced = false
      let observer = mounted.fixture.access.objectWillChange.sink {
        if mounted.fixture.access.phase == .draining && !announced {
          announced = true
          joining.fulfill()
        }
      }
      let waiting = await XCTWaiter().fulfillment(of: [joining], timeout: 3)
      XCTAssertEqual(waiting, .completed)
      let drainingHost = coordinator.safe
      let drainingAppeared = await appeared(drainingHost)
      XCTAssertTrue(drainingAppeared)
      XCTAssertTrue(coordinator.safe === drainingHost)
      XCTAssertFalse(coordinator.privacy.isHidden)
      XCTAssertTrue(coordinator.privacy.isUserInteractionEnabled)
      XCTAssertFalse(mounted.fixture.store.contentIsReady)
      held.release()
      await operation.value
      await mounted.fixture.access.waitForReadmission()
      withExtendedLifetime(observer) {}
    }
  }
#endif
