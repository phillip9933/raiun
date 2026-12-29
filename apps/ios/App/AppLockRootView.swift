import SwiftUI

/// The native owner outlives this wrapper if a live presentation still needs retirement.
@MainActor
struct AppLockRootView: View {
  @ObservedObject var store: AppStore
  let owner: AppLockSceneHost.Owner
  let preferredScheme: ColorScheme?
  @StateObject private var inbox = IncomingNote()
  @Environment(\.scenePhase) private var phase

  var body: some View {
    ProtectedWindow(inbox: inbox, store: store, owner: owner, preferredScheme: preferredScheme)
      .onOpenURL { url in
        if url.isFileURL {
          inbox.receive(url)
        } else {
          store.resumeOAuth(url: url)
        }
      }
      .onChange(of: phase) { _, phase in
        if phase == .background { inbox.cancel() }
      }
      .onChange(of: store.selectedAccount?.id) { previous, current in
        if previous != nil && previous != current { inbox.cancel() }
      }
  }
}

@MainActor
private struct ProtectedWindow: UIViewControllerRepresentable {
  let inbox: IncomingNote
  let store: AppStore
  let owner: AppLockSceneHost.Owner
  let preferredScheme: ColorScheme?

  func makeUIViewController(context: Context) -> AppLockSceneHost.Container {
    let container = owner.makeContainer(store: store, preferredScheme: preferredScheme)
    container.incomingNote = inbox
    return container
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
