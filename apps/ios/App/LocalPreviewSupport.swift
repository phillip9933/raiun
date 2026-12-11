import Foundation
import QuickLook
import RaiunCore
import SwiftUI

struct LocalPreviewRequest: Identifiable, Sendable {
  let id = UUID()
  let account: SavedAccount
  let record: OfflineRecord
  let url: URL

  var cloud: CloudAccount {
    CloudAccount(id: account.id, server: account.server, displayName: account.displayName)
  }

  func admit() throws {
    try RecentFilesStore.validatePresentationMetadata(account: cloud, record: record)
    guard url.isFileURL, url.query == nil, url.fragment == nil
    else { throw LocalPreviewError.unavailable }
  }
}

/// Minted only after the owned Quick Look controller has appeared and all local
/// admission checks pass. Dismissal does not revoke this already accepted event.
struct LocalPreviewReceipt: Sendable {
  let request: LocalPreviewRequest
  let presentedAt: Date
  let admission: UUID
}

enum LocalPreviewError: LocalizedError {
  case unavailable, unsupported
  var errorDescription: String? {
    switch self {
    case .unavailable: "This saved file could not be previewed. Unlock your device and try again."
    case .unsupported: "Quick Look cannot preview this file type."
    }
  }
}

final class LocalPreviewItem: NSObject, QLPreviewItem {
  let previewItemURL: URL?
  let previewItemTitle: String?
  init(url: URL, title: String) {
    previewItemURL = url
    previewItemTitle = title
  }
}

final class LocalPreviewDataSource: NSObject, QLPreviewControllerDataSource {
  let item: LocalPreviewItem
  init(item: LocalPreviewItem) { self.item = item }
  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
  func previewController(_ controller: QLPreviewController, previewItemAt index: Int)
    -> any QLPreviewItem
  { item }
}

@MainActor
final class LocalPreviewPresentationHost {
  fileprivate(set) weak var controller: UIViewController?

  func resolvedPresenter() -> UIViewController? {
    guard let anchor = controller?.viewIfLoaded, let window = anchor.window,
      let root = window.rootViewController
    else { return nil }
    var visible = root
    while let presented = visible.presentedViewController { visible = presented }
    // Present from the sheet that owns this anchor. UIKit can redirect a request
    // from a zero-size child, especially during a compact modal adaptation.
    guard visible !== root, !visible.isBeingPresented, !visible.isBeingDismissed,
      let content = visible.viewIfLoaded, content.window === window,
      anchor.isDescendant(of: content)
    else { return nil }
    return visible
  }
}

struct LocalPreviewAnchor: UIViewControllerRepresentable {
  enum Target {
    case presenter(LocalPreviewPresenter)
    case scopedHost(LocalPreviewPresentationHost)

    @MainActor func attach(_ controller: UIViewController) {
      switch self {
      case .presenter(let presenter): presenter.attach(controller)
      case .scopedHost(let host): host.controller = controller
      }
    }

    @MainActor func detach(_ controller: UIViewController) {
      switch self {
      case .presenter(let presenter): presenter.detach(controller)
      case .scopedHost(let host):
        if host.controller === controller { host.controller = nil }
      }
    }
  }

  let target: Target

  init(presenter: LocalPreviewPresenter) { target = .presenter(presenter) }
  init(host: LocalPreviewPresentationHost) { target = .scopedHost(host) }

  func makeCoordinator() -> Target { target }
  func makeUIViewController(context: Context) -> UIViewController {
    let controller = UIViewController()
    controller.view.backgroundColor = .clear
    controller.view.isUserInteractionEnabled = false
    target.attach(controller)
    return controller
  }
  func updateUIViewController(_ controller: UIViewController, context: Context) {
    target.attach(controller)
  }
  static func dismantleUIViewController(
    _ controller: UIViewController, coordinator: Target
  ) {
    coordinator.detach(controller)
  }
}

#if DEBUG
  // DEV-LIMIT(IOS-011): Deterministic UIKit lifecycle callbacks, never a renderer.
  @MainActor
  struct LocalPreviewTestDriver {
    let protectedDataAvailable: () -> Bool
    let canPreview: (LocalPreviewItem) -> Bool
    let present: (QLPreviewController, @escaping @MainActor @Sendable () -> Void) -> Void
    let visible: (QLPreviewController) -> Bool
    let dismiss: (QLPreviewController, @escaping @MainActor @Sendable () -> Void) -> Void
  }
#endif
