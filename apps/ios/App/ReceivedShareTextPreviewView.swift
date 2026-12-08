import RaiunCore
import SwiftUI

struct ReceivedShareTextPreviewView: View {
  let context: AccountSearchContext
  let share: ReceivedShare
  let parent: ReceivedShareDescendant?
  let file: ReceivedShareTextFile
  let filename: String

  @EnvironmentObject private var store: AppStore
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @State private var requestID: UUID?
  @State private var state: LoadState = .loading

  private enum LoadState {
    case loading
    case loaded(SceneAccess, String)
    case unavailable
  }

  private struct SceneAccess: Equatable {
    let scene: AppLockSceneState.ID
    let revision: UUID
  }

  private var sceneAccess: SceneAccess? {
    guard scenePhase == .active, let sceneID,
      store.receivedSharesAreCurrent(context, in: sceneID),
      let revision = store.appLock.activeSceneRevision(sceneID)
    else { return nil }
    return SceneAccess(scene: sceneID, revision: revision)
  }

  var body: some View {
    let access = sceneAccess
    Group {
      if let access {
        switch state {
        case .loading:
          ProgressView("Opening text file…")
        case .loaded(let owner, let text) where owner == access:
          ScrollView {
            Group {
              if text.isEmpty {
                Text("This file is empty.")
              } else {
                Text(verbatim: text)
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
          }
        case .loaded, .unavailable:
          Text("Shared items are unavailable.")
        }
      } else {
        Text("Shared items are unavailable.")
      }
    }
    .privacySensitive()
    .opaqueNavigationBarOnModernIOS()
    .navigationTitle(access == nil ? Text("Shared with me") : Text(verbatim: filename))
    .navigationBarTitleDisplayMode(.inline)
    .task(id: access) { await load(with: access) }
    .onChange(of: access) { _, current in
      if current == nil { clear() }
    }
    .onDisappear { clear() }
  }

  private func load(with access: SceneAccess?) async {
    guard !Task.isCancelled, sceneAccess == access else { return }
    clear()
    guard let access else { return }
    let request = UUID()
    requestID = request
    do {
      let text = try await store.receivedShareText(
        file, in: share, parent: parent, context: context, scene: access.scene)
      guard canPublish(request, access: access) else { return }
      state = .loaded(access, text)
    } catch {
      guard canPublish(request, access: access) else { return }
      state = .unavailable
    }
  }

  private func canPublish(_ request: UUID, access: SceneAccess) -> Bool {
    !Task.isCancelled && requestID == request && sceneAccess == access
  }

  private func clear() {
    requestID = nil
    state = .loading
  }
}
