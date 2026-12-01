import Foundation
import QuickLook
import RaiunCore
import UIKit

/// Completion means the owned controller has finished dismissal, not rendering.
/// Cancelling a waiter never grants permission to remove bytes still in use.
@MainActor
final class LocalPreviewLifetime {
  let id: UUID
  private(set) var isFinished = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var onFinished: (@MainActor () -> Void)?

  fileprivate init(id: UUID, onFinished: @escaping @MainActor () -> Void) {
    self.id = id
    self.onFinished = onFinished
  }

  func waitUntilFinished() async {
    guard !isFinished else { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  fileprivate func finish() {
    guard !isFinished else { return }
    isFinished = true
    let callback = onFinished
    onFinished = nil
    let waiting = waiters
    waiters = []
    callback?()
    for waiter in waiting { waiter.resume() }
  }
}

/// Records only that UIKit presented Quick Look, never that its renderer succeeded.
/// UIKit invokes present's completion after the presented controller.viewDidAppear.
@MainActor
// Xcode 16's Objective-C dismissal requirements lack actor annotations. This
// conformance keeps synchronous UIKit dismissal handling on MainActor and adds
// a runtime isolation assertion at the legacy protocol boundary.
// https://www.swift.org/migration/documentation/swift-6-concurrency-migration-guide/commonproblems/
final class LocalPreviewPresenter: NSObject, @preconcurrency QLPreviewControllerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  @MainActor private final class Session {
    let request: LocalPreviewRequest
    let controller = QLPreviewController()
    let dataSource: LocalPreviewDataSource
    let current: @MainActor () -> Bool
    let fileURL: @MainActor () throws -> URL
    let admission: UUID
    let onPresented: @MainActor (LocalPreviewReceipt) -> Void
    let lifetime: LocalPreviewLifetime
    var notified = false
    var presentationPending = true
    var dismissalInFlight = false

    init(
      request: LocalPreviewRequest, admission: UUID, current: @escaping @MainActor () -> Bool,
      fileURL: @escaping @MainActor () throws -> URL,
      onPresented: @escaping @MainActor (LocalPreviewReceipt) -> Void,
      onFinished: @escaping @MainActor () -> Void
    ) {
      self.request = request
      self.current = current
      self.fileURL = fileURL
      self.admission = admission
      self.onPresented = onPresented
      lifetime = LocalPreviewLifetime(id: request.id, onFinished: onFinished)
      dataSource = LocalPreviewDataSource(
        item: LocalPreviewItem(url: request.url, title: request.record.item.name))
      controller.dataSource = dataSource
    }
  }

  private weak var host: UIViewController?
  private var active: Session?
  private var retiring: [UUID: Session] = [:]
  private var drains = 0
  #if DEBUG
    // DEV-LIMIT(IOS-011): No lifecycle override initializer or storage in Release.
    private let testDriver: LocalPreviewTestDriver?
    private let nativeProbe: NativeProbe?

    /// Passive synthetic-hosted evidence. This never selects the replacing lifecycle driver.
    init(nativeProbe: NativeProbe) {
      testDriver = nil
      self.nativeProbe = nativeProbe
      super.init()
    }

    init(testDriver: LocalPreviewTestDriver) {
      self.testDriver = testDriver
      nativeProbe = nil
      super.init()
    }
  #endif

  override init() {
    #if DEBUG
      testDriver = nil
      nativeProbe = nil
    #endif
    super.init()
  }

  func attach(_ host: UIViewController) {
    #if DEBUG
      observe(.attach)
    #endif
    if self.host !== host {
      invalidate()
      self.host = host
      #if DEBUG
        observe(.hostAttached)
      #endif
    }
  }

  func detach(_ host: UIViewController) {
    #if DEBUG
      observe(.detach)
    #endif
    guard self.host === host else { return }
    invalidate()
    self.host = nil
  }

  @discardableResult
  func present(
    record: OfflineRecord, account: SavedAccount, admission: UUID,
    current: @escaping @MainActor () -> Bool,
    fileURL: @escaping @MainActor () throws -> URL,
    onPresented: @escaping @MainActor (LocalPreviewReceipt) -> Void,
    onFinished: @escaping @MainActor () -> Void = {}
  ) throws -> LocalPreviewLifetime {
    guard drains == 0 else { throw LocalPreviewError.unavailable }
    invalidate()
    guard current(), protectedDataAvailable else { throw LocalPreviewError.unavailable }
    try RecentFilesStore.validatePresentationMetadata(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName), record: record)
    let request = LocalPreviewRequest(account: account, record: record, url: try fileURL())
    try request.admit()
    let session = Session(
      request: request, admission: admission, current: current, fileURL: fileURL,
      onPresented: onPresented, onFinished: onFinished)
    guard supports(session.dataSource.item) else { throw LocalPreviewError.unsupported }
    guard current(), ready else { throw LocalPreviewError.unavailable }
    active = session
    session.controller.delegate = self
    let completion: @MainActor @Sendable () -> Void = {
      [weak self, weak controller = session.controller] in
      guard let self, let controller else { return }
      #if DEBUG
        self.observe(.completionEntered, controller: controller)
      #endif
      self.completed(request.id, controller: controller)
    }
    #if DEBUG
      if let testDriver {
        testDriver.present(session.controller, completion)
        return session.lifetime
      }
    #endif
    #if DEBUG
      observe(.presentRequested, session: session)
    #endif
    host?.present(session.controller, animated: true, completion: completion)
    session.controller.presentationController?.delegate = self
    return session.lifetime
  }

  func validate(_ ticket: UUID) throws {
    guard let session = active, session.request.id == ticket,
      session.current(), protectedDataAvailable, visible(session.controller)
    else { throw LocalPreviewError.unavailable }
    try session.request.admit()
    guard try session.fileURL().standardizedFileURL == session.request.url.standardizedFileURL
    else { throw LocalPreviewError.unavailable }
  }

  private func completed(_ ticket: UUID, controller: QLPreviewController) {
    guard let session = session(for: controller), session.request.id == ticket else { return }
    session.presentationPending = false
    guard active === session else {
      requestDismissal(session)
      return
    }
    do { try validate(ticket) } catch {
      #if DEBUG
        observe(.validationRejected, session: session)
      #endif
      invalidate()
      return
    }
    #if DEBUG
      observe(.validationAccepted, session: session)
    #endif
    guard !session.notified else { return }
    session.notified = true
    session.onPresented(
      LocalPreviewReceipt(
        request: session.request, presentedAt: Date(), admission: session.admission))
  }

  /// Revoke future completion callbacks before asking UIKit to dismiss.
  func invalidate(dismiss shouldDismiss: Bool = true) {
    #if DEBUG
      observe(.invalidate)
    #endif
    if let session = active {
      active = nil
      retiring[session.request.id] = session
    }
    if shouldDismiss {
      for session in Array(retiring.values) { requestDismissal(session) }
    }
  }

  /// Cancels only this exact presentation; a replaced preview remains independent.
  func dismiss(_ lifetime: LocalPreviewLifetime) {
    #if DEBUG
      observe(.dismissRequested)
    #endif
    if let session = active, session.lifetime === lifetime {
      active = nil
      retiring[session.request.id] = session
      requestDismissal(session)
    } else if let session = retiring[lifetime.id], session.lifetime === lifetime {
      requestDismissal(session)
    }
  }

  /// Shared Offline/online removal barrier. Do not delete backing files merely
  /// because invalidate() returned: UIKit can still be dismissing a controller.
  func invalidateAndWait() async {
    drains += 1
    defer { drains -= 1 }
    var lifetimes = retiring.values.map(\.lifetime)
    if let active { lifetimes.append(active.lifetime) }
    invalidate()
    for lifetime in lifetimes { await lifetime.waitUntilFinished() }
  }

  func previewControllerWillDismiss(_ controller: QLPreviewController) {
    if active?.controller === controller { invalidate(dismiss: false) }
  }
  func previewControllerDidDismiss(_ controller: QLPreviewController) { dismissed(controller) }
  func presentationControllerWillDismiss(_ presentationController: UIPresentationController) {
    if active?.controller === presentationController.presentedViewController {
      invalidate(dismiss: false)
    }
  }
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    if let controller = presentationController.presentedViewController as? QLPreviewController {
      dismissed(controller)
    }
  }

  private func dismissed(_ controller: QLPreviewController) {
    guard let session = session(for: controller) else { return }
    finish(session)
  }

  private func session(for controller: QLPreviewController) -> Session? {
    if let active, active.controller === controller { return active }
    return retiring.values.first { $0.controller === controller }
  }

  private func finish(_ session: Session) {
    guard !session.lifetime.isFinished else { return }
    if active === session { active = nil }
    retiring[session.request.id] = nil
    session.controller.dataSource = nil
    session.controller.delegate = nil
    session.controller.presentationController?.delegate = nil
    session.lifetime.finish()
    #if DEBUG
      observe(.finished, session: session)
    #endif
  }

  #if DEBUG
    private func observe(
      _ reason: NativeProbe.Reason, session supplied: Session? = nil,
      controller suppliedController: QLPreviewController? = nil
    ) {
      nativeProbe?.record(reason) {
        let session: Session?
        if let suppliedController {
          session = supplied ?? self.session(for: suppliedController)
        } else {
          session = supplied ?? active
        }
        return NativeProbe.Facts(
          host: host, controller: suppliedController ?? session?.controller,
          knownSession: session != nil, active: session != nil && active === session,
          retiring: session.map { retiring[$0.request.id] === $0 } ?? false,
          pending: session?.presentationPending ?? false,
          dismissing: session?.dismissalInFlight ?? false,
          finished: session?.lifetime.isFinished ?? false)
      }
    }

    // DEV-LIMIT(IOS-011): Fixed numeric/boolean evidence on the real UIKit path only.
    @MainActor
    final class NativeProbe {
      static let marker = "RaiunPreviewNativeObservation-v1"
      static let maximumEvents = 64
      static let maximumBytes = 32 * 1_024

      enum Reason: String, Codable {
        case attach, hostAttached, detach, presentRequested, completionEntered
        case validationAccepted, validationRejected, invalidate, dismissRequested, finished
        case mounted, appearanceWaitEnded, dismissalWaitEnded
      }

      struct Facts: Encodable {
        let app: Int
        let scene: Int
        let key: Bool
        let hidden: Bool
        let hostWindow: Bool
        let controllerWindow: Bool
        let presenting: Bool
        let beingPresented: Bool
        let beingDismissed: Bool
        let dataSource: Bool
        let protectedData: Bool
        let knownSession: Bool
        let active: Bool
        let retiring: Bool
        let pending: Bool
        let dismissing: Bool
        let finished: Bool
        let waitKnown: Bool
        let waitCompleted: Bool

        @MainActor
        init(
          host: UIViewController?, controller: QLPreviewController?,
          window supplied: UIWindow? = nil, knownSession: Bool = false,
          active: Bool = false, retiring: Bool = false,
          pending: Bool = false, dismissing: Bool = false, finished: Bool = false,
          waitCompleted: Bool? = nil
        ) {
          let window = supplied ?? host?.viewIfLoaded?.window ?? controller?.viewIfLoaded?.window
          app = UIApplication.shared.applicationState.rawValue
          scene = window?.windowScene?.activationState.rawValue ?? -2
          key = window?.isKeyWindow ?? false
          hidden = window?.isHidden ?? true
          hostWindow = host?.viewIfLoaded?.window != nil
          controllerWindow = controller?.viewIfLoaded?.window != nil
          presenting = controller?.presentingViewController != nil
          beingPresented = controller?.isBeingPresented ?? false
          beingDismissed = controller?.isBeingDismissed ?? false
          dataSource = controller?.dataSource != nil
          protectedData = UIApplication.shared.isProtectedDataAvailable
          self.knownSession = knownSession
          self.active = active
          self.retiring = retiring
          self.pending = pending
          self.dismissing = dismissing
          self.finished = finished
          waitKnown = waitCompleted != nil
          self.waitCompleted = waitCompleted ?? false
        }
      }

      private struct Event: Encodable {
        let sequence: Int
        let uptime: TimeInterval
        let reason: Reason
        let facts: Facts
      }
      private struct Trace: Encodable {
        let schema: Int
        let marker: String
        let maximumEvents: Int
        let maximumBytes: Int
        let laterEventsMayBeMissing: Bool
        let finalized: Bool
        let atEventLimit: Bool
        let atByteLimit: Bool
        let encodingFailed: Bool
        let events: [Event]
      }
      private var events: [Event] = []
      private var finalized = false
      private var atEventLimit = false
      private var atByteLimit = false
      private var encodingFailed = false

      func record(_ reason: Reason, facts: @MainActor () -> Facts) {
        // Do not deduplicate: repeated callbacks and their order are diagnostic evidence.
        guard !finalized, !atEventLimit, !atByteLimit, !encodingFailed else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        guard uptime.isFinite else {
          encodingFailed = true
          return
        }
        events.append(Event(sequence: events.count, uptime: uptime, reason: reason, facts: facts()))
        guard let data = encoded() else {
          encodingFailed = true
          return
        }
        if data.count > Self.maximumBytes {
          events.removeLast()
          atByteLimit = true
        }
        atEventLimit = events.count == Self.maximumEvents
      }

      func stage(
        _ reason: Reason, window: UIWindow, host: UIViewController,
        waitCompleted: Bool
      ) {
        record(reason) {
          Facts(
            host: host, controller: host.presentedViewController as? QLPreviewController,
            window: window, waitCompleted: waitCompleted)
        }
      }

      func finish() -> Data? {
        finalized = true
        guard let data = encoded(), data.count <= Self.maximumBytes else { return nil }
        return data
      }

      private func encoded() -> Data? {
        try? JSONEncoder().encode(
          Trace(
            schema: 1, marker: Self.marker, maximumEvents: Self.maximumEvents,
            maximumBytes: Self.maximumBytes, laterEventsMayBeMissing: true,
            finalized: finalized, atEventLimit: atEventLimit, atByteLimit: atByteLimit,
            encodingFailed: encodingFailed, events: events))
      }
    }
  #endif

  private var protectedDataAvailable: Bool {
    #if DEBUG
      if let testDriver { return testDriver.protectedDataAvailable() }
    #endif
    return UIApplication.shared.isProtectedDataAvailable
  }
  private var ready: Bool {
    #if DEBUG
      if testDriver != nil { return true }
    #endif
    return host?.viewIfLoaded?.window != nil && host?.presentedViewController == nil
      && host?.isBeingDismissed == false
  }
  private func supports(_ item: LocalPreviewItem) -> Bool {
    #if DEBUG
      if let testDriver { return testDriver.canPreview(item) }
    #endif
    return QLPreviewController.canPreview(item)
  }
  private func visible(_ controller: QLPreviewController) -> Bool {
    #if DEBUG
      if let testDriver { return testDriver.visible(controller) }
    #endif
    return controller.presentingViewController != nil && controller.viewIfLoaded?.window != nil
      && !controller.isBeingDismissed
  }
  private func requestDismissal(_ session: Session) {
    guard !session.lifetime.isFinished, !session.dismissalInFlight else { return }
    let controller = session.controller
    let completion: @MainActor @Sendable () -> Void = { [weak self, weak controller] in
      guard let self, let controller else { return }
      self.dismissed(controller)
    }
    #if DEBUG
      if let testDriver {
        session.dismissalInFlight = true
        testDriver.dismiss(controller, completion)
        return
      }
    #endif
    // Revocation during the presentation transition must keep its backing bytes.
    // Its eventual completion will request actual dismissal without a receipt.
    guard !session.presentationPending else { return }
    guard controller.presentingViewController != nil else {
      if controller.viewIfLoaded?.window == nil { finish(session) }
      return
    }
    session.dismissalInFlight = true
    controller.dismiss(animated: false, completion: completion)
  }
}
