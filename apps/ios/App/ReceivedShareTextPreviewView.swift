import RaiunCore
import SwiftUI

struct ReceivedShareTextPreviewView: View {
  enum Source {
    case folder(ReceivedShareTextFile, parent: ReceivedShareDescendant?)
    case direct(ReceivedShareTransferFile)
  }

  let context: AccountSearchContext
  let share: ReceivedShare
  let source: Source
  let filename: String

  @EnvironmentObject private var store: AppStore
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @State private var requestID: UUID?
  @State private var attempted = false
  @State private var state: LoadState = .loading

  private enum LoadState {
    case loading
    case loaded(SceneAccess, String)
    case unavailable
    case failed(LocalizedStringKey)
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
    if case .direct = source, !store.receivedShareTransfersAreAvailable { return nil }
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
        case .failed(let notice):
          Text(notice).fixedSize(horizontal: false, vertical: true)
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
    .onChange(of: access) { previous, current in
      if previous != nil, current != previous { clear() }
    }
    .onDisappear { clear() }
  }

  private func load(with access: SceneAccess?) async {
    guard let access, !attempted, !Task.isCancelled, sceneAccess == access else { return }
    attempted = true
    let request = UUID()
    requestID = request
    do {
      let text: String
      switch source {
      case .folder(let file, let parent):
        text = try await store.receivedShareText(
          file, in: share, parent: parent, context: context, scene: access.scene)
      case .direct(let file):
        let bytes = try await store.readReceivedShareCopy(
          file, share: share, context: context, scene: access.scene, revision: access.revision)
        text = try file.decodeTextPreview(bytes)
      }
      guard canPublish(request, access: access) else { return }
      state = .loaded(access, text)
    } catch {
      guard canPublish(request, access: access) else { return }
      state = .failed(receivedShareTransferNotice(error) ?? "The shared file could not be opened.")
    }
  }

  private func canPublish(_ request: UUID, access: SceneAccess) -> Bool {
    !Task.isCancelled && requestID == request && sceneAccess == access
  }

  private func clear() {
    requestID = nil
    state = .unavailable
  }
}
