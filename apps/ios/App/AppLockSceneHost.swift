import Combine
import Foundation
import SwiftUI
import UIKit

/// A redraw signal after UIKit has uncovered the admitted host. It grants no access.
final class AppLockPresentationObservation: ObservableObject {
  @Published private(set) var revision: UUID?

  #if DEBUG
    // Passive counter. The existing acknowledgement publishes only after readmission.
    fileprivate(set) var syntheticCoverCount: Int? = {
      let args = ProcessInfo.processInfo.arguments
      return args.contains("--ui-testing") && args.contains("--ui-lock-window-diagnostics")
        ? 0 : nil
    }()
  #endif

  @MainActor
  fileprivate func acknowledged(_ revision: UUID) {
    self.revision = revision
  }
}

/// UIKit presentation ownership only. AppLockController remains the sole authority.
@MainActor
enum AppLockSceneHost {
  @MainActor
  final class Owner {
    private var scenes: [ObjectIdentifier: Coordinator] = [:]

    func makeContainer(store: AppStore, preferredScheme: ColorScheme?) -> Container {
      Container(store: store, owner: self, preferredScheme: preferredScheme)
    }

    func attach(_ container: Container) {
      guard let window = container.viewIfLoaded?.window, let scene = window.windowScene,
        window.rootViewController != nil, scene.activationState != .unattached
      else {
        container.coordinator?.reconcileDisposal()
        return
      }
      if container.rejectedAttachment {
        container.rejectAttachment(in: window)
        return
      }
      let key = ObjectIdentifier(scene)
      if let previous = container.coordinator,
        previous.window !== window || previous.scene !== scene
      {
        container.rejectAttachment(in: window)
        previous.dispose()
        previous.reconcileDisposal()
        return
      }
      if let existing = scenes[key] {
        if existing.container === container && existing.window === window {
          existing.reconcile()
          return
        }
        container.rejectAttachment(in: window)
        existing.dispose()
        existing.reconcileDisposal()
        return
      }
      let coordinator = Coordinator(container: container, window: window, scene: scene, owner: self)
      scenes[key] = coordinator
      container.coordinator = coordinator
      coordinator.start()
    }

    fileprivate func release(_ coordinator: Coordinator) {
      let key = ObjectIdentifier(coordinator.scene)
      if scenes[key] === coordinator { scenes[key] = nil }
    }
  }

  @MainActor
  final class Coordinator {
    let container: Container
    let scene: UIWindowScene
    let window: UIWindow
    let privacy: PrivacyWindow
    let presentationObservation = AppLockPresentationObservation()
    private let backupHubTab = BackupHubTabSelection()
    private(set) var safe: HostingRoot
    private weak var owner: Owner?
    private weak var windowRoot: UIViewController?
    private var sceneID: AppLockSceneState.ID?
    private var epoch: UUID
    private var localState: AppLockSceneState.Activation
    private var shortcutSceneEpoch = UUID()
    private var content: HostingRoot?
    private var admitted: HostingRoot?
    private var pendingPresentationAcknowledgement: UUID?
    #if DEBUG
      private var observedAdmission = false
      private var dockOwnerProbeCount = 0
      private var lastDockOwnerProbe: String?
    #endif
    private let navigationHistory = AppLockModalVisibility.NavigationHistory()
    private var modalTransition: ModalTransition?
    private var retirement: Retirement?
    private var disposed = false
    private var disposalRecheck: Task<Void, Never>?
    private var disconnected = false
    private var reconciling = false
    private var again = false
    private var observers: [NSObjectProtocol] = []
    private var subscriptions: Set<AnyCancellable> = []
    private var safeState: SafeState?
    private let originalInteraction: Bool
    #if DEBUG
      private var windowDiagnosticCount = 0
      private var windowDiagnosticRecords: Set<String> = []
      private var modalRejectionDiagnosticCount = 0
      private var modalRejectionRecords: Set<String> = []
    #endif
    private let originalAccessibility: Bool
    #if DEBUG
      private var partialSheetDiagnosticCount = 0
      private var lastPartialSheetDiagnostic: String?
    #endif

    private struct SafeState: Equatable {
      let phase: AppLockController.Phase
      let error: DeviceAuthenticationError?
      let action: AppLockView.Action?
      let waiting: Bool
    }

    @MainActor
    private final class Retirement {
      let host: HostingRoot
      var presentations: [UIViewController] = []
      var attempt: UUID?
      var retries = 0
      var retryAttached = false
      var pendingRetry: Task<Void, Never>?
      init(_ host: HostingRoot) { self.host = host }
    }

    @MainActor
    private final class ModalTransition {
      let host: HostingRoot
      let epoch: UUID
      let completion: AppLockModalVisibility.Completion
      var completed = false
      init(host: HostingRoot, epoch: UUID, completion: AppLockModalVisibility.Completion) {
        self.host = host
        self.epoch = epoch
        self.completion = completion
      }
    }

    fileprivate init(container: Container, window: UIWindow, scene: UIWindowScene, owner: Owner) {
      self.container = container
      self.window = window
      self.scene = scene
      self.owner = owner
      windowRoot = window.rootViewController
      epoch = container.store.appLock.presentationIdentity
      localState = Self.state(of: scene)
      originalInteraction = window.isUserInteractionEnabled
      originalAccessibility = window.accessibilityElementsHidden
      safe = HostingRoot(rootView: AnyView(Color(uiColor: .systemBackground).ignoresSafeArea()))
      privacy = PrivacyWindow(windowScene: scene)
      privacy.windowLevel = .normal + 1
      privacy.backgroundColor = .systemBackground
      privacy.isOpaque = true
      privacy.rootViewController = safe
      privacy.overrideUserInterfaceStyle =
        container.preferredScheme.map { $0 == .dark ? .dark : .light } ?? .unspecified
    }

    fileprivate func start() {
      cover()
      safe.changed = { [weak self] in self?.reconcile() }
      observe(UIScene.willDeactivateNotification, object: scene) { $0.sceneEvent(.inactive) }
      observe(UIScene.didEnterBackgroundNotification, object: scene) { $0.sceneEvent(.background) }
      observe(UIScene.didActivateNotification, object: scene) { $0.sceneEvent(.active) }
      observe(UIScene.didDisconnectNotification, object: scene) { $0.disconnect() }
      observe(UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil) {
        $0.cover()
        #if RAIUN_VAULT_LINKED
          $0.container.store.encryptedSpaceBrowser.revoke()
        #endif
        $0.container.store.appLock.protectedDataChanged(false)
        $0.reconcile()
      }
      observe(UIApplication.protectedDataDidBecomeAvailableNotification, object: nil) {
        $0.container.store.appLock.protectedDataChanged(true)
        $0.reconcile()
      }
      let access = container.store.appLock
      sceneID = access.registerScene(state: activation, at: ProcessInfo.processInfo.systemUptime)
      #if RAIUN_VAULT_LINKED
        if let sceneID {
          container.store.encryptedSpaceBrowser.biometricSceneChanged(.active, in: sceneID)
        }
      #endif
      access.objectWillChange.sink { [weak self] _ in self?.reconcile() }.store(in: &subscriptions)
      container.store.objectWillChange.sink { [weak self] _ in self?.reconcile() }
        .store(in: &subscriptions)
      reconcile()
      container.store.startRestorationIfNeeded()
    }

    private func observe(
      _ name: Notification.Name, object: AnyObject?,
      action: @escaping @MainActor (Coordinator) -> Void
    ) {
      observers.append(
        NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) {
          [weak self] _ in
          // UIKit lifecycle notifications are delivered on the main thread. No queued hop.
          precondition(Thread.isMainThread)
          MainActor.assumeIsolated { if let self { action(self) } }
        })
    }

    private var activation: AppLockSceneState.Activation { localState }

    private static func state(of scene: UIWindowScene) -> AppLockSceneState.Activation {
      switch scene.activationState {
      case .foregroundActive: .active
      case .foregroundInactive: .inactive
      default: .background
      }
    }

    private func sceneEvent(_ state: AppLockSceneState.Activation) {
      guard !disconnected else { return }
      if state == .active && localState != .active {
        retirement?.retries = 0
      }
      if localState != state { shortcutSceneEpoch = UUID() }
      localState = state
      if state != .active {
        stopOwnedScanBatch()
        cover()
        #if RAIUN_VAULT_LINKED
          if let sceneID {
            container.store.encryptedSpaceBrowser.biometricSceneChanged(state, in: sceneID)
          } else {
            container.store.encryptedSpaceBrowser.revoke()
          }
        #endif
      }
      if let sceneID {
        container.store.appLock.sceneChanged(
          sceneID, to: state, at: ProcessInfo.processInfo.systemUptime)
        #if RAIUN_VAULT_LINKED
          if state == .active {
            container.store.encryptedSpaceBrowser.biometricSceneChanged(.active, in: sceneID)
          }
        #endif
      }
      // A same-host return need not generate another appearance/layout callback.
      reconcile()
    }

    private func cover() {
      navigationHistory.clear()
      #if DEBUG
        if observedAdmission, privacy.isHidden {
          presentationObservation.syntheticCoverCount? += 1
        }
      #endif
      if privacy.frame != scene.coordinateSpace.bounds {
        privacy.frame = scene.coordinateSpace.bounds
      }
      privacy.isUserInteractionEnabled = false
      privacy.isHidden = false
      window.isUserInteractionEnabled = false
      window.accessibilityElementsHidden = true
      #if DEBUG
        logWindowDiagnostic(.covered)
      #endif
    }

    func reconcile() {
      guard !disconnected else { return }
      if reconciling {
        again = true
        return
      }
      reconciling = true
      repeat {
        again = false
        reconcileOnce()
      } while again && !disconnected
      reconciling = false
    }

    private func reconcileOnce() {
      if disposed {
        #if DEBUG
          observeCover(.disposed)
        #endif
        cover()
        releaseDisposedIfDetached()
        return
      }
      guard window.windowScene === scene, window.rootViewController === windowRoot else {
        #if DEBUG
          observeCover(.windowOwner)
        #endif
        cover()
        return
      }
      let store = container.store
      let access = store.appLock
      if epoch != access.presentationIdentity {
        #if DEBUG
          observeCover(.epochChanged)
        #endif
        cover()
        epoch = access.presentationIdentity
        window.endEditing(true)
        if let content {
          // Physical retirement belongs to this host, independently of a later seal epoch.
          retirement = Retirement(content)
          self.content = nil
          admitted = nil
          modalTransition = nil
        }
      }
      updateSafeRoot()
      guard activation == .active, sceneID != nil else {
        #if DEBUG
          logWindowDiagnostic(.sceneInactive)
          observeCover(.sceneInactive)
        #endif
        cover()
        return
      }
      guard access.contentIsReady, store.contentIsReady else {
        #if DEBUG
          logWindowDiagnostic(.readiness)
          observeCover(.readiness)
        #endif
        cover()
        enableSafeIfAttached()
        return
      }
      if let retirement {
        #if DEBUG
          observeCover(.retirement)
        #endif
        cover()
        enableSafeIfAttached()
        retire(retirement)
        return
      }
      if content == nil { installContent() }
      guard let content, presentationIsCurrent(content) else {
        #if DEBUG
          observeCover(.presentationCurrent)
        #endif
        cover()
        return
      }
      let acknowledged =
        admitted === content
        ? visibleRetainedGraph(content) : attached(content, to: window, covering: window.bounds)
      if acknowledged, presentationIsCurrent(content) {
        let wasCovered = !privacy.isHidden
        admitted = content
        #if DEBUG
          observedAdmission = true
        #endif
        window.isUserInteractionEnabled = originalInteraction
        window.accessibilityElementsHidden = originalAccessibility
        privacy.isUserInteractionEnabled = false
        privacy.isHidden = true
        if wasCovered {
          // UIKit may complete acknowledgement during a SwiftUI layout pass.
          let revision = UUID()
          pendingPresentationAcknowledgement = revision
          DispatchQueue.main.async { [weak self, weak content] in
            guard let self, self.pendingPresentationAcknowledgement == revision else { return }
            self.pendingPresentationAcknowledgement = nil
            guard let content, self.admitted === content,
              self.presentationIsCurrent(content), self.privacy.isHidden
            else { return }
            self.presentationObservation.acknowledged(revision)
          }
        }
        #if DEBUG
          logWindowDiagnostic(.admitted)
          observeCover(.admitted)
        #endif
      } else {
        #if DEBUG
          if acknowledged { observeCover(.finalCurrent) }
        #endif
        cover()
      }
    }

    private func presentationIsCurrent(_ host: HostingRoot) -> Bool {
      let access = container.store.appLock
      return !disposed && !disconnected && sceneID != nil && retirement == nil
        && content === host && host.parent === container && windowRoot != nil
        && window.windowScene === scene && window.rootViewController === windowRoot
        && epoch == access.presentationIdentity && access.contentIsReady
        && container.store.contentIsReady && activation == .active
        && scene.activationState == .foregroundActive && !window.isHidden
        && !container.view.bounds.isEmpty && host.view.bounds.size == container.view.bounds.size
    }

    private func visibleRetainedGraph(_ host: HostingRoot) -> Bool {
      guard let root = windowRoot else {
        #if DEBUG
          observeCover(.modalRootMissing)
        #endif
        return false
      }
      let current = modalTransition
      let completion = current?.completed == true ? current?.completion : nil
      switch AppLockModalVisibility.assess(
        in: root, containing: host, window: window, completed: completion,
        navigationHistory: navigationHistory)
      {
      case .visible:
        #if DEBUG
          if let current, !current.completed { observeCover(.modalPending) }
        #endif
        return current == nil || current?.completed == true
      case .partial:
        // A partial modal does not replace the admitted root's physical acknowledgement.
        let transitionComplete = current == nil || current?.completed == true
        let hostAttached =
          transitionComplete
          && attached(host, to: window, covering: window.bounds)
        let hostVisible =
          hostAttached
          && AppLockModalVisibility.hasVisibleAncestry(host.view, to: window)
        let acknowledged = transitionComplete && hostAttached && hostVisible
        #if DEBUG
          if !acknowledged {
            logWindowDiagnostic(.partialRoot)
            logPartialSheetRejection(
              host, transitionComplete: transitionComplete, hostAttached: hostAttached,
              admissionVisible: hostVisible)
            observeCover(.partialRoot)
          }
        #endif
        return acknowledged
      case .noModal:
        let acknowledged =
          (current == nil || current?.completed == true)
          && attached(host, to: window, covering: window.bounds)
        #if DEBUG
          if !acknowledged {
            logWindowDiagnostic(.noModalRoot)
            observeCover(.noModalRoot)
          }
        #endif
        return acknowledged
      case .retainedNavigation:
        let acknowledged =
          (current == nil || current?.completed == true)
          && attached(host, to: window, covering: window.bounds)
          && AppLockModalVisibility.hasVisibleAncestry(host.view, to: window)
        #if DEBUG
          if acknowledged { logWindowDiagnostic(.retainedNavigation) }
        #endif
        return acknowledged
      case .unavailable(let stage):
        #if DEBUG
          logWindowDiagnostic(.modalUnavailable, stage: stage)
          logModalRejection(stage)
          observeCover(.modalUnavailable, stage: stage)
        #else
          _ = stage
        #endif
        return false
      case .transitioning(let transition, let subjects):
        if let current, !current.completed {
          #if DEBUG
            observeCover(.modalPending)
          #endif
          return false
        }
        let record = ModalTransition(
          host: host, epoch: epoch,
          completion: AppLockModalVisibility.Completion(coordinator: transition, subjects: subjects)
        )
        modalTransition = record
        #if DEBUG
          logWindowDiagnostic(.modalPending)
          logNavigationRejection(transition, subjects: subjects)
          observeCover(.modalTransition)
        #endif
        // The real completion may run even if registration returns false. Never retry it.
        transition.animate(alongsideTransition: nil) { [weak self, weak record] _ in
          guard let self, let record, self.modalTransition === record,
            self.epoch == record.epoch, self.admitted === record.host, !self.disposed
          else { return }
          record.completed = true
          #if DEBUG
            self.logWindowDiagnostic(.modalCompleted)
            self.observeCover(.modalCompletion)
          #endif
          self.reconcile()
        }
        return false
      }
    }

    #if DEBUG
      private enum WindowDiagnosticEvent: String {
        case covered, admitted, modalPending, modalCompleted, modalUnavailable
        case partialRoot, noModalRoot, retainedNavigation, readiness, sceneInactive
      }

      /// Synthetic UI-test diagnostics only. Record no account, view, or accessibility text.
      private func logWindowDiagnostic(
        _ event: WindowDiagnosticEvent, stage: AppLockModalVisibility.RejectionStage? = nil
      ) {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--ui-testing"),
          arguments.contains("--ui-lock-window-diagnostics"), windowDiagnosticCount < 32
        else { return }
        let values = [
          event.rawValue,
          window.isUserInteractionEnabled ? "1" : "0",
          window.accessibilityElementsHidden ? "1" : "0",
          privacy.isHidden ? "1" : "0",
          privacy.isUserInteractionEnabled ? "1" : "0",
          modalTransition == nil ? "0" : "1",
          modalTransition?.completed == true ? "1" : "0",
          activation == .active ? "1" : "0",
          scene.activationState == .foregroundActive ? "1" : "0",
          observedAdmission ? "1" : "0",
          container.store.appLock.contentIsReady ? "1" : "0",
          container.store.contentIsReady ? "1" : "0",
          stage?.rawValue ?? "-",
        ]
        let record = values.joined(separator: ",")
        guard windowDiagnosticRecords.insert(record).inserted else { return }
        windowDiagnosticCount += 1
        NSLog("RAIUN_UI_LOCK_WINDOW_DIAG %@", record)
      }

      private func logNavigationRejection(
        _ transition: any UIViewControllerTransitionCoordinator, subjects: Set<ObjectIdentifier>
      ) {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("--ui-testing"), args.contains("--ui-lock-window-diagnostics"),
          windowDiagnosticCount < 32,
          let from = transition.viewController(forKey: .from),
          let to = transition.viewController(forKey: .to),
          let nav = to.parent as? UINavigationController
        else { return }
        let flags = [
          from.parent === nav, nav.children.contains { $0 === from }, from.isMovingFromParent,
          from.viewIfLoaded?.window === window,
          from.viewIfLoaded?.isDescendant(of: transition.containerView) == true,
          nav.children.contains { $0 === to }, nav.topViewController === to,
          nav.viewIfLoaded.map { transition.containerView.isDescendant(of: $0) } == true,
          transition.containerView.window === window, transition.presentationStyle == .none,
          nav.transitionCoordinator.map { ($0 as AnyObject) === (transition as AnyObject) } == true,
          subjects.contains(ObjectIdentifier(nav)), subjects.contains(ObjectIdentifier(to)),
          subjects.contains(ObjectIdentifier(from)), from.isBeingDismissed, to.isBeingPresented,
        ]
        windowDiagnosticCount += 1
        NSLog("RAIUN_UI_LOCK_WINDOW_DIAG navigation,%@", flags.map { $0 ? "1" : "0" }.joined())
      }

      /// A separate small budget preserves the first post-transition denial after lifecycle chatter.
      private func logModalRejection(_ stage: AppLockModalVisibility.RejectionStage) {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--ui-testing"),
          arguments.contains("--ui-lock-window-diagnostics"),
          modalRejectionDiagnosticCount < 8
        else { return }

        var leaf: UIViewController?
        var current = windowRoot
        var visited: Set<ObjectIdentifier> = []
        while let candidate = current?.presentedViewController,
          visited.insert(ObjectIdentifier(candidate)).inserted
        {
          leaf = candidate
          current = candidate
        }
        let view = leaf?.viewIfLoaded
        let frame = view.flatMap { $0.window === window ? $0.convert($0.bounds, to: window) : nil }
        let finite =
          frame.map {
            [$0.minX, $0.minY, $0.width, $0.height].allSatisfy(\.isFinite)
          } == true
        let contained = frame.map { window.bounds.contains($0) } == true
        let offset =
          frame.map {
            String(format: "%.1f,%.1f,%.1f,%.1f", $0.minX, $0.minY, $0.width, $0.height)
          } ?? "unattached"
        let values = [
          stage.rawValue,
          "scene-active=\(activation == .active)",
          "scene-foreground=\(scene.activationState == .foregroundActive)",
          "window-owner=\(window.windowScene === scene && window.rootViewController === windowRoot)",
          "host-parent=\(admitted?.parent === container)",
          "host-attached=\(admitted?.viewIfLoaded?.window === window)",
          "leaf-attached=\(view?.window === window)",
          "leaf-frame-finite=\(finite)",
          "leaf-frame-contained=\(contained)",
          "leaf-frame=\(offset)",
        ].joined(separator: " ")
        guard modalRejectionRecords.insert(values).inserted else { return }
        modalRejectionDiagnosticCount += 1
        NSLog("RAIUN_UI_LOCK_MODAL_REJECTION_V1 %@", values)
      }

      /// Bounded geometry and ownership evidence for a denied partial-sheet admission.
      private func logPartialSheetRejection(
        _ host: HostingRoot, transitionComplete: Bool, hostAttached: Bool, admissionVisible: Bool
      ) {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--ui-testing"),
          arguments.contains("--ui-lock-window-diagnostics"),
          partialSheetDiagnosticCount < 8
        else { return }

        let view = host.viewIfLoaded
        let frame = view.map { $0.convert($0.bounds, to: window) }
        let frameFinite =
          frame.map {
            [$0.minX, $0.minY, $0.width, $0.height].allSatisfy(\.isFinite)
          } == true
        let frameMatchesWindow = frame.map { $0 == window.bounds } == true
        let viewVisible =
          view.map { AppLockModalVisibility.hasVisibleAncestry($0, to: window) }
          == true
        func rectangle(_ rectangle: CGRect?) -> String {
          guard let rectangle,
            [rectangle.minX, rectangle.minY, rectangle.width, rectangle.height].allSatisfy(
              \.isFinite)
          else { return "unavailable" }
          return String(
            format: "%.1f,%.1f,%.1f,%.1f", locale: Locale(identifier: "en_US_POSIX"),
            rectangle.minX, rectangle.minY, rectangle.width, rectangle.height)
        }
        func affine(_ transform: CGAffineTransform) -> String {
          String(
            format: "%.3f,%.3f,%.3f,%.3f,%.1f,%.1f", locale: Locale(identifier: "en_US_POSIX"),
            transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty)
        }
        func layerTransform(_ transform: CATransform3D) -> String {
          let values = [
            transform.m11, transform.m12, transform.m13, transform.m14,
            transform.m21, transform.m22, transform.m23, transform.m24,
            transform.m31, transform.m32, transform.m33, transform.m34,
            transform.m41, transform.m42, transform.m43, transform.m44,
          ]
          guard values.allSatisfy(\.isFinite) else { return "non-finite" }
          return values.map {
            String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), $0)
          }
          .joined(separator: ",")
        }
        var leaf = windowRoot
        for _ in 0..<8 {
          guard let presented = leaf?.presentedViewController else { break }
          leaf = presented
        }
        let leafView = leaf?.viewIfLoaded
        let sheet = leaf?.sheetPresentationController
        let presentationContainer = sheet?.containerView
        var geometry: [String] = []
        var ancestor = view
        for index in 0..<8 {
          guard let current = ancestor else { break }
          let converted = current.convert(current.bounds, to: window)
          let presentation = current.layer.presentation()?.transform
          geometry.append(
            "index=\(index) type=\(String(describing: type(of: current))) frame=\(rectangle(converted)) bounds=\(rectangle(current.bounds)) affine=\(affine(current.transform)) layer=\(layerTransform(current.layer.transform)) child-layer=\(layerTransform(current.layer.sublayerTransform)) presentation=\(presentation.map(layerTransform) ?? "unavailable") hidden=\(current.isHidden) clips=\(current.clipsToBounds) alpha=\(String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), current.alpha)) owns-presentation-container=\(current === presentationContainer) in-presentation-container=\(presentationContainer.map { current.isDescendant(of: $0) } == true)"
          )
          ancestor = current.superview
        }
        let flags = [
          "stage=partial-sheet-admission",
          "transition-complete=\(transitionComplete)",
          "host-attached-admission=\(hostAttached)",
          "host-visible-admission=\(admissionVisible)",
          "host-parent-current=\(host.parent === container)",
          "host-appeared=\(host.appeared)",
          "host-view-loaded=\(view != nil)",
          "host-visible-ancestry=\(viewVisible)",
          "host-view-in-window=\(view?.window === window)",
          "container-view-in-window=\(container.viewIfLoaded?.window === window)",
          "container-view-bounds-nonempty=\(container.viewIfLoaded?.bounds.isEmpty == false)",
          "host-bounds-match-container=\(host.viewIfLoaded?.bounds.size == container.viewIfLoaded?.bounds.size)",
          "frame-finite=\(frameFinite)",
          "frame-matches-window=\(frameMatchesWindow)",
          "window-scene-current=\(window.windowScene === scene)",
          "window-root-current=\(window.rootViewController === windowRoot)",
          "scene-active=\(activation == .active)",
          "scene-foreground=\(scene.activationState == .foregroundActive)",
          "window-visible=\(!window.isHidden)",
        ].joined(separator: " ")
        let frames = [
          "stage=partial-sheet-frames",
          "window-bounds=\(rectangle(window.bounds))",
          "host-frame=\(rectangle(frame))",
          "host-bounds=\(rectangle(view?.bounds))",
          "container-bounds=\(rectangle(container.viewIfLoaded?.bounds))",
          "container-frame=\(container.viewIfLoaded.map { rectangle($0.convert($0.bounds, to: window)) } ?? "unavailable")",
          "host-direct-child=\(view?.superview === container.viewIfLoaded)",
          "modal-type=\(leaf.map { String(describing: type(of: $0)) } ?? "unavailable")",
          "modal-style=\(leaf?.modalPresentationStyle.rawValue ?? -1)",
          "modal-has-sheet-controller=\(sheet != nil)",
          "modal-detent-count=\(sheet?.detents.count ?? -1)",
          "modal-selected-detent=\(sheet?.selectedDetentIdentifier?.rawValue ?? "unavailable")",
          "modal-frame=\(leafView.map { rectangle($0.convert($0.bounds, to: window)) } ?? "unavailable")",
        ].joined(separator: " ")
        let record = ([flags, frames] + geometry).joined(separator: "\n")
        guard record != lastPartialSheetDiagnostic else { return }
        lastPartialSheetDiagnostic = record
        partialSheetDiagnosticCount += 1
        let sample = partialSheetDiagnosticCount
        NSLog("RAIUN_UI_LOCK_PARTIAL_SHEET_V1 sample=%d %@", sample, flags)
        NSLog("RAIUN_UI_LOCK_PARTIAL_SHEET_V1 sample=%d %@", sample, frames)
        for ancestor in geometry {
          NSLog(
            "RAIUN_UI_LOCK_PARTIAL_SHEET_V1 sample=%d stage=partial-sheet-ancestor %@", sample,
            ancestor)
        }
      }

      private func observeCover(
        _ reason: AppLockUITestFixture.CoverReason,
        stage: AppLockModalVisibility.RejectionStage? = nil
      ) {
        guard observedAdmission, let fixture = container.store.appLockUITestFixture else { return }
        fixture.observeCover(reason, stage: stage, phase: container.store.appLock.phase) {
          let host = self.content
          let view = host?.viewIfLoaded
          let frame = view.map { $0.convert($0.bounds, to: self.window) }
          let fullFrame =
            frame.map {
              [$0.minX, $0.minY, $0.width, $0.height].allSatisfy(\.isFinite)
                && $0 == self.window.bounds
            } == true
          return [
            self.epoch == self.container.store.appLock.presentationIdentity,
            self.activation == .active, self.scene.activationState == .foregroundActive,
            self.sceneID != nil, self.container.store.appLock.contentIsReady,
            self.container.store.contentIsReady,
            self.window.windowScene === self.scene && self.windowRoot != nil
              && self.window.rootViewController === self.windowRoot,
            host.map { self.admitted === $0 } == true, host?.appeared == true,
            view?.window === self.window, fullFrame,
            view.map { AppLockModalVisibility.hasVisibleAncestry($0, to: self.window) } == true,
            self.modalTransition != nil, self.modalTransition?.completed == true,
            view.map { self.container.viewIfLoaded?.bounds.size == $0.bounds.size } == true,
            host?.parent === self.container,
            !self.privacy.isHidden,
          ]
        }
      }
    #endif

    private func updateSafeRoot() {
      let access = container.store.appLock
      let action: AppLockView.Action?
      if disposed || access.isWaitingForProtectedData {
        action = nil
      } else if access.phase == .locked, access.confirmedSettings?.enabled == true {
        action = .unlock
      } else if access.phase == .blocked {
        action = access.settingsAreUnresolved ? .reconcile : .retry
      } else {
        action = nil
      }
      let state = SafeState(
        phase: access.phase == .ready ? .preparing : access.phase,
        error: access.authenticationError, action: action, waiting: access.isWaitingForProtectedData
      )
      applyAppearance()
      guard safeState != state else { return }
      safeState = state
      let replacement = HostingRoot(rootView: AnyView(Color(uiColor: .systemBackground)))
      replacement.rootView = AnyView(
        AppLockView(
          phase: state.phase, authenticationError: state.error, action: action,
          waitingForProtectedData: state.waiting
        ) { [weak self, weak replacement] in
          guard let replacement, let action else { return }
          self?.performAction(from: replacement, action: action)
        }
        .tint(RaiunTheme.accent))
      safe = replacement
      safe.changed = { [weak self, weak replacement] in
        guard let self, self.safe === replacement else { return }
        self.reconcile()
      }
      privacy.isUserInteractionEnabled = false
      privacy.rootViewController = safe
    }

    private func applyAppearance() {
      let style: UIUserInterfaceStyle =
        container.preferredScheme.map { $0 == .dark ? .dark : .light } ?? .unspecified
      privacy.overrideUserInterfaceStyle = style
      content?.overrideUserInterfaceStyle = style
    }

    private func attached(_ host: HostingRoot, to target: UIWindow, covering bounds: CGRect) -> Bool
    {
      guard host.appeared, let view = host.viewIfLoaded, view.window === target,
        target.windowScene === scene, !target.isHidden, !bounds.isEmpty,
        activation == .active, scene.activationState == .foregroundActive
      else { return false }
      let frame = view.convert(view.bounds, to: target)
      return [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite)
        && frame == bounds
    }

    private func enableSafeIfAttached() {
      guard privacy.rootViewController === safe, privacy.isOpaque, privacy.alpha == 1,
        attached(safe, to: privacy, covering: privacy.bounds), !disposed, sceneID != nil
      else { return }
      privacy.isUserInteractionEnabled = true
    }

    func performAction(from host: HostingRoot, action: AppLockView.Action) {
      guard safe === host, safeState?.action == action,
        !disposed, activation == .active, let sceneID, !privacy.isHidden,
        privacy.isUserInteractionEnabled
      else { return }
      let access = container.store.appLock
      switch action {
      case .unlock: access.requestUnlock(from: sceneID)
      case .reconcile: _ = access.requestSettingsReconciliation(from: sceneID)
      case .retry:
        let expected = epoch
        Task { @MainActor [weak self] in
          guard let self, !self.disposed, self.epoch == expected,
            self.sceneID == sceneID, self.activation == .active, self.safe === host,
            self.safeState?.action == action
          else { return }
          await access.retryPreparation()
        }
      }
    }

    private func installContent() {
      cover()
      let store = container.store
      let host = HostingRoot(rootView: AnyView(Color(uiColor: .systemBackground)))
      let actions = AppLockSettingsActions(
        request: { [weak self, weak host] preferences in
          guard let self, let host, let sceneID = self.sceneID,
            self.admitted === host, self.presentationIsCurrent(host), self.privacy.isHidden
          else { return nil }
          return store.appLock.requestSettingsChange(to: preferences, from: sceneID)
        },
        cancel: { [weak self, weak host] requestID in
          guard let self, let host, let sceneID = self.sceneID,
            self.admitted === host, self.presentationIsCurrent(host), self.privacy.isHidden
          else { return }
          store.appLock.cancelSettingsChange(requestID, from: sceneID)
        })
      host.rootView = AnyView(
        RootView(
          presentationObservation: presentationObservation, incomingNote: container.incomingNote,
          admittedShortcutScene: {
            [weak self, weak host] in
            guard let self, let host else { return nil }
            let admitted = self.admitted === host
            let presentationCurrent = admitted && self.presentationIsCurrent(host)
            #if DEBUG
              self.recordDockOwnerProbe(
                admitted: admitted, presentationCurrent: presentationCurrent)
            #endif
            guard presentationCurrent, self.privacy.isHidden else { return nil }
            return SavedShortcutPresentation(
              epoch: self.shortcutSceneEpoch,
              hasPresentation: host.presentedViewController != nil
                || self.window.rootViewController?.presentedViewController != nil)
          }
        )
        .environmentObject(store).environmentObject(store.library)
        .environment(\.appLockSettingsActions, actions)
        .environment(\.raiunSceneID, sceneID)
        .environment(\.raiunBackupHubTab, backupHubTab)
        .modifier(RaiunPaletteScope()))
      content = host
      host.changed = { [weak self] in self?.reconcile() }
      container.addChild(host)
      if container.appeared { host.beginAppearanceTransition(true, animated: false) }
      host.view.frame = container.view.bounds
      host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      container.view.addSubview(host.view)
      host.didMove(toParent: container)
      if container.appeared { host.endAppearanceTransition() }
    }

    #if DEBUG
      private func recordDockOwnerProbe(admitted: Bool, presentationCurrent: Bool) {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--ui-testing"), arguments.contains("--ui-storm-transfers-test"),
          dockOwnerProbeCount < 12
        else { return }
        let probe =
          "admitted-host=\(admitted) presentation-current=\(presentationCurrent) privacy-hidden=\(privacy.isHidden)"
        guard lastDockOwnerProbe != probe else { return }
        lastDockOwnerProbe = probe
        dockOwnerProbeCount += 1
        NSLog("%@", "RAIUN_UI_DOCK_TRANSFER_FIXTURE_V1 owner \(probe)")
      }
    #endif

    private func retire(_ record: Retirement) {
      guard record.pendingRetry == nil, let root = windowRoot else { return }
      let graph = presentationGraph(root)
      guard graph.isEmpty || record.retries < 4 else { return }
      if let outstanding = record.attempt {
        // Only supersede a missing UIKit callback at the point where a
        // replacement dismissal can actually be sent to the owned window.
        guard record.retryAttached, !graph.isEmpty else { return }
        if graph.contains(where: { $0.isBeingPresented || $0.isBeingDismissed }) {
          retryRetirement(record, id: outstanding, awaitingCompletion: true)
          return
        }
      }
      let id = UUID()
      record.attempt = id
      record.retryAttached = false
      for node in graph where !record.presentations.contains(where: { $0 === node }) {
        record.presentations.append(node)
      }
      let finished = { [weak self, weak record, weak root] in
        guard let self, let record, self.retirement === record, record.attempt == id,
          !self.disposed, !self.disconnected
        else { return }
        record.pendingRetry?.cancel()
        record.pendingRetry = nil
        record.retryAttached = false
        guard let root, self.windowRoot === root, self.window.rootViewController === root,
          self.window.windowScene === self.scene
        else {
          record.attempt = nil
          return
        }
        guard self.presentationGraph(root).isEmpty,
          record.presentations.allSatisfy({
            $0.presentingViewController == nil && $0.viewIfLoaded?.window == nil
              && !$0.isBeingPresented && !$0.isBeingDismissed
          })
        else {
          self.retryRetirement(record, id: id)
          return
        }
        let host = record.host
        if host.parent === self.container {
          let wasAppeared = host.appeared
          host.willMove(toParent: nil)
          if wasAppeared { host.beginAppearanceTransition(false, animated: false) }
          host.viewIfLoaded?.removeFromSuperview()
          if wasAppeared { host.endAppearanceTransition() }
          host.removeFromParent()
        }
        guard host.parent == nil, host.viewIfLoaded?.window == nil,
          self.presentationGraph(root).isEmpty
        else {
          self.retryRetirement(record, id: id)
          return
        }
        self.retirement = nil
        self.reconcile()
      }
      if graph.isEmpty {
        finished()
      } else if graph.contains(where: { $0.isBeingPresented || $0.isBeingDismissed }) {
        retryRetirement(record, id: id)
      } else {
        // A late completion may still arrive. A timer can ask for another
        // dismissal of an attached presentation, never acknowledge detachment.
        retryRetirement(record, id: id, awaitingCompletion: true)
        root.dismiss(animated: false, completion: finished)
      }
    }

    private func retryRetirement(
      _ record: Retirement, id: UUID, awaitingCompletion: Bool = false
    ) {
      guard record.retries < 4 else {
        if !awaitingCompletion { record.attempt = nil }
        return
      }
      record.pendingRetry = Task { @MainActor [weak self, weak record] in
        do { try await Task.sleep(for: .milliseconds(awaitingCompletion ? 750 : 250)) } catch {
          return
        }
        guard let self, let record, !Task.isCancelled, self.retirement === record,
          !self.disposed, !self.disconnected, record.attempt == id
        else { return }
        record.pendingRetry = nil
        record.retries += 1
        if awaitingCompletion {
          record.retryAttached = true
        } else {
          record.attempt = nil
        }
        self.reconcile()
      }
    }

    private func presentationGraph(_ root: UIViewController) -> [UIViewController] {
      var seen: Set<ObjectIdentifier> = []
      var result: [UIViewController] = []
      func visit(_ node: UIViewController) {
        guard seen.insert(ObjectIdentifier(node)).inserted else { return }
        if let presented = node.presentedViewController {
          result.append(presented)
          visit(presented)
        }
        for child in node.children { visit(child) }
      }
      visit(root)
      return result
    }

    func dispose() {
      guard !disposed, !disconnected else { return }
      disposed = true
      cover()
      container.store.appLock.lock()
      if let sceneID {
        self.sceneID = nil
        container.store.appLock.unregisterScene(sceneID, at: ProcessInfo.processInfo.systemUptime)
      }
      reconcile()
    }

    func reconcileDisposal() {
      guard disposed, !disconnected else { return }
      reconcile()
      guard !disconnected, disposalRecheck == nil else { return }
      // UIKit may notify within its root setter. Verify once after that callback;
      // scheduling never substitutes for the complete detachment checks below.
      disposalRecheck = Task { @MainActor [weak self] in
        guard let self else { return }
        defer { self.disposalRecheck = nil }
        guard self.disposed, !self.disconnected else { return }
        self.reconcile()
      }
    }

    private func releaseDisposedIfDetached() {
      guard window.isHidden, window.rootViewController == nil,
        container.viewIfLoaded?.window == nil,
        (presentationGraph(windowRoot ?? container) + (retirement?.presentations ?? [])).allSatisfy(
          {
            $0.presentingViewController == nil && $0.viewIfLoaded?.window == nil
              && !$0.isBeingPresented && !$0.isBeingDismissed
          }),
        content?.viewIfLoaded?.window == nil, retirement?.host.viewIfLoaded?.window == nil
      else { return }
      disconnect()
    }

    private func stopOwnedScanBatch() {
      guard let sceneID, let batch = container.store.activeScanBatch,
        batch.ownerScene == sceneID
      else { return }
      batch.stop()
    }

    private func disconnect() {
      guard !disconnected else { return }
      disconnected = true
      stopOwnedScanBatch()
      #if RAIUN_VAULT_LINKED
        container.store.encryptedSpaceBrowser.sceneDisconnected(sceneID)
      #endif
      disposalRecheck?.cancel()
      disposalRecheck = nil
      retirement?.pendingRetry?.cancel()
      if let sceneID {
        self.sceneID = nil
        container.store.appLock.unregisterScene(sceneID, at: ProcessInfo.processInfo.systemUptime)
      }
      for observer in observers { NotificationCenter.default.removeObserver(observer) }
      observers = []
      subscriptions.removeAll()
      for host in [content, retirement?.host].compactMap({ $0 }) {
        host.changed = nil
        if host.parent === container {
          host.willMove(toParent: nil)
          host.viewIfLoaded?.removeFromSuperview()
          host.removeFromParent()
        }
      }
      content = nil
      admitted = nil
      retirement = nil
      modalTransition = nil
      safe.changed = nil
      privacy.isHidden = true
      privacy.rootViewController = nil
      owner?.release(self)
    }
  }
}
