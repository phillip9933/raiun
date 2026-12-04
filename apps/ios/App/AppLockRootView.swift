import SwiftUI

/// The native owner outlives this wrapper if a live presentation still needs retirement.
@MainActor
struct AppLockRootView: UIViewControllerRepresentable {
  let store: AppStore
  let owner: AppLockSceneHost.Owner
  let preferredScheme: ColorScheme?

  func makeUIViewController(context: Context) -> AppLockSceneHost.Container {
    owner.makeContainer(store: store, preferredScheme: preferredScheme)
  }

  func updateUIViewController(_ controller: AppLockSceneHost.Container, context: Context) {
    controller.preferredScheme = preferredScheme
    controller.coordinator?.reconcile()
  }

  static func dismantleUIViewController(
    _ controller: AppLockSceneHost.Container, coordinator: Void
  ) {
    controller.coordinator?.dispose()
  }
}
