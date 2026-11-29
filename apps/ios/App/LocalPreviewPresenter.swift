import Foundation
import QuickLook
import RaiunCore
import UIKit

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
    var notified = false

    init(
      request: LocalPreviewRequest, admission: UUID, current: @escaping @MainActor () -> Bool,
      fileURL: @escaping @MainActor () throws -> URL,
      onPresented: @escaping @MainActor (LocalPreviewReceipt) -> Void
    ) {
      self.request = request
      self.current = current
      self.fileURL = fileURL
      self.admission = admission
      self.onPresented = onPresented
      dataSource = LocalPreviewDataSource(
        item: LocalPreviewItem(url: request.url, title: request.record.item.name))
      controller.dataSource = dataSource
    }
  }

  private weak var host: UIViewController?
  private var active: Session?
  private var retiring: [UUID: Session] = [:]
  #if DEBUG
    // DEV-LIMIT(IOS-011): No lifecycle override initializer or storage in Release.
    private let testDriver: LocalPreviewTestDriver?
    init(testDriver: LocalPreviewTestDriver) {
      self.testDriver = testDriver
      super.init()
    }
  #endif

  override init() {
    #if DEBUG
      testDriver = nil
    #endif
    super.init()
  }

  func attach(_ host: UIViewController) {
    if self.host !== host {
      invalidate()
      self.host = host
    }
  }

  func detach(_ host: UIViewController) {
    guard self.host === host else { return }
    invalidate()
    self.host = nil
  }

  func present(
    record: OfflineRecord, account: SavedAccount, admission: UUID,
    current: @escaping @MainActor () -> Bool,
    fileURL: @escaping @MainActor () throws -> URL,
    onPresented: @escaping @MainActor (LocalPreviewReceipt) -> Void
  ) throws {
    invalidate()
    guard current(), protectedDataAvailable else { throw LocalPreviewError.unavailable }
    try RecentFilesStore.validatePresentationMetadata(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName), record: record)
    let request = LocalPreviewRequest(account: account, record: record, url: try fileURL())
    try request.admit()
    let session = Session(
      request: request, admission: admission, current: current, fileURL: fileURL,
      onPresented: onPresented)
    guard supports(session.dataSource.item) else { throw LocalPreviewError.unsupported }
    guard current(), ready else { throw LocalPreviewError.unavailable }
    active = session
    session.controller.delegate = self
    let completion: @MainActor @Sendable () -> Void = {
      [weak self, weak controller = session.controller] in
      guard let self, let controller else { return }
      self.completed(request.id, controller: controller)
    }
    #if DEBUG
      if let testDriver {
        testDriver.present(session.controller, completion)
        return
      }
    #endif
    host?.present(session.controller, animated: true, completion: completion)
    session.controller.presentationController?.delegate = self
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
    guard let session = active, session.request.id == ticket, session.controller === controller
    else {
      dismiss(controller, ticket: ticket)
      return
    }
    do { try validate(ticket) } catch {
      invalidate()
      return
    }
    guard !session.notified else { return }
    session.notified = true
    session.onPresented(
      LocalPreviewReceipt(
        request: session.request, presentedAt: Date(), admission: session.admission))
  }

  /// Revoke future completion callbacks before asking UIKit to dismiss.
  func invalidate(dismiss shouldDismiss: Bool = true) {
    if let session = active {
      active = nil
      retiring[session.request.id] = session
    }
    if shouldDismiss {
      for (id, session) in Array(retiring) { dismiss(session.controller, ticket: id) }
    }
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
    if active?.controller === controller { invalidate(dismiss: false) }
    retiring = retiring.filter { $0.value.controller !== controller }
  }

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
  private func dismiss(_ controller: QLPreviewController, ticket: UUID) {
    #if DEBUG
      if let testDriver {
        testDriver.dismiss(controller)
        retiring[ticket] = nil
        return
      }
    #endif
    guard controller.presentingViewController != nil else {
      retiring[ticket] = nil
      return
    }
    controller.dismiss(animated: false) { [weak self] in self?.retiring[ticket] = nil }
  }
}
