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

struct LocalPreviewAnchor: UIViewControllerRepresentable {
  let presenter: LocalPreviewPresenter
  func makeCoordinator() -> LocalPreviewPresenter { presenter }
  func makeUIViewController(context: Context) -> UIViewController {
    let controller = UIViewController()
    controller.view.backgroundColor = .clear
    controller.view.isUserInteractionEnabled = false
    presenter.attach(controller)
    return controller
  }
  func updateUIViewController(_ controller: UIViewController, context: Context) {
    presenter.attach(controller)
  }
  static func dismantleUIViewController(
    _ controller: UIViewController, coordinator: LocalPreviewPresenter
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
