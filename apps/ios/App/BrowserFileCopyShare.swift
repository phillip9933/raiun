import Combine
import Foundation
import RaiunCore
import SwiftUI
import UIKit

struct FileCopyAccess: Sendable {
  let target: FileActionsTarget
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let admission: AppLockController.Admission
}

extension AppStore {
  var ordinaryFileCopyAvailable: Bool {
    !isUITest && appLock.confirmedSettings?.enabled == false
  }

  func fileCopyAccess(for item: CloudItem, in scene: AppLockSceneState.ID?) throws
    -> FileCopyAccess
  {
    try OrdinaryFileCopyReader.validateSource(item)
    guard ordinaryFileCopyAvailable, let context = searchContext(), let space = selectedSpace,
      let scene, let revision = appLock.ownerSceneRevision(scene)
    else { throw CancellationError() }
    let target = FileActionsTarget(session: context, space: space, folder: folder, item: item)
    let access = FileCopyAccess(
      target: target, scene: scene, sceneRevision: revision,
      admission: try appLock.captureAdmission())
    guard fileCopyIsCurrent(access) else { throw CancellationError() }
    return access
  }

  func fileCopyIsCurrent(_ access: FileCopyAccess) -> Bool {
    ordinaryFileCopyAvailable && access.target.isCurrent(in: self)
      && appLock.accepts(access.admission)
      && appLock.ownerSceneRevision(access.scene) == access.sceneRevision
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
  }

  func prepareFileCopy(_ access: FileCopyAccess) async throws -> OrdinaryFileCopy {
    let requireCurrent: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard self.fileCopyIsCurrent(access) else { throw CancellationError() }
    }
    try requireCurrent()
    let account = access.target.session.account
    let (item, space) = (access.target.item, access.target.space)
    let reader = OrdinaryFileCopyReader(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    let credential = try await credential(account)
    try requireCurrent()
    let copy = try await network {
      try await reader.read(
        for: item, in: space, credential: credential, requireCurrent: { try await requireCurrent() }
      )
    }
    try requireCurrent()
    return copy
  }
}

/// Owned by the Browser window. An activity can keep its own copy of bytes already supplied.
@MainActor
final class BrowserFileCopyShare: ObservableObject {
  @Published private(set) var preparing = false
  private weak var anchor: UIViewController?
  private var request: UUID?
  private var work: Task<Void, Never>?
  private var payload: FileCopyShareDataProvider?

  func attach(_ anchor: UIViewController) { self.anchor = anchor }

  @discardableResult
  func start(_ access: FileCopyAccess, in store: AppStore) -> Bool {
    guard request == nil, store.fileCopyIsCurrent(access), anchor?.viewIfLoaded?.window != nil
    else { return false }
    let ticket = UUID()
    request = ticket
    preparing = true
    work = Task { [weak self, weak store] in
      guard let self else { return }
      defer {
        if self.request == ticket {
          self.preparing = false
          self.work = nil
          if self.payload == nil { self.request = nil }
        }
      }
      guard let store else { return }
      do {
        let copy = try await store.prepareFileCopy(access)
        try Task.checkCancellation()
        guard self.request == ticket, store.fileCopyIsCurrent(access) else { return }
        try self.present(.file(copy, access), store: store, ticket: ticket)
      } catch is CancellationError {
      } catch {
        if self.request == ticket, store.fileCopyIsCurrent(access) {
          store.message = String(localized: "Could not prepare a copy to share.")
        }
      }
    }
    return true
  }

  func invalidate() {
    request = nil
    work?.cancel()
    work = nil
    preparing = false
    payload?.invalidate()
    payload = nil
  }

  func shareLink(_ link: PermanentFileLink, access: PermanentLinkCopy, in store: AppStore) throws {
    guard request == nil, access.canShare(in: store) else { throw CancellationError() }
    let ticket = UUID()
    request = ticket
    do {
      try present(.link(link, access), store: store, ticket: ticket)
    } catch {
      if request == ticket { invalidate() }
      throw error
    }
  }

  private enum Item {
    case file(OrdinaryFileCopy, FileCopyAccess)
    case link(PermanentFileLink, PermanentLinkCopy)
  }

  private func present(_ item: Item, store: AppStore, ticket: UUID) throws {
    guard let anchorView = anchor?.viewIfLoaded, let window = anchorView.window,
      let host = window.rootViewController, host.presentedViewController == nil,
      host.viewIfLoaded?.window === window
    else { throw FileCopyShareDataProvider.AdmissionError.unavailable }
    let current: @MainActor @Sendable (AppStore) -> Bool
    switch item {
    case .file(_, let access): current = { $0.fileCopyIsCurrent(access) }
    case .link(_, let access): current = { access.canShare(in: $0) }
    }
    let owner: @MainActor @Sendable () -> Bool = { [weak self, weak store, weak window] in
      guard let store else { return false }
      return self?.request == ticket && current(store)
        && window?.windowScene?.activationState == .foregroundActive
    }
    let payload: FileCopyShareDataProvider
    switch item {
    case .file(let copy, _):
      payload = try FileCopyShareDataProvider(
        data: copy.bytes, name: copy.name, isCurrentOwner: owner)
    case .link(let link, _):
      payload = try FileCopyShareDataProvider(link: link, isCurrentOwner: owner)
    }
    let activity = try payload.makeActivityViewController { [weak self, weak store] outcome in
      guard let self, self.request == ticket else { return }
      self.invalidate()
      if outcome == .failed, let store, current(store) {
        store.message = String(localized: "The copy could not be shared.")
      }
    }
    self.payload = payload
    if host.traitCollection.userInterfaceIdiom == .pad {
      activity.modalPresentationStyle = .popover
    }
    if let popover = activity.popoverPresentationController {
      popover.sourceView = anchorView
      popover.sourceRect = anchorView.bounds
    }
    host.present(activity, animated: true) { [weak self, weak activity, weak host] in
      guard let activity, let host, self?.request != ticket,
        host.presentedViewController === activity
      else { return }
      host.dismiss(animated: false)
    }
  }
}

struct BrowserFileCopyAnchor: UIViewControllerRepresentable {
  let model: BrowserFileCopyShare

  func makeUIViewController(context: Context) -> UIViewController {
    let controller = UIViewController()
    controller.view.backgroundColor = .clear
    model.attach(controller)
    return controller
  }

  func updateUIViewController(_ controller: UIViewController, context: Context) {
    model.attach(controller)
  }
}
