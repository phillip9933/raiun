import RaiunCore
import SwiftUI

struct ReceivedShareImagePreviewView: View {
  enum Source {
    case folder(ReceivedShareImageFile, parent: ReceivedShareDescendant?)
    case direct(ReceivedShareTransferFile)
  }

  let context: AccountSearchContext
  let share: ReceivedShare
  let source: Source
  let filename: String

  @EnvironmentObject private var store: AppStore
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @State private var didStart = false
  @State private var state: LoadState = .loading

  private enum LoadState {
    case loading
    case loaded(SceneAccess, CGImage)
    case unavailable
    case failed(LocalizedStringKey)
  }

  private struct SceneAccess: Equatable {
    let scene: AppLockSceneState.ID
    let revision: UUID
  }

  private struct DecodedImage: @unchecked Sendable {
    let bitmap: CGImage
  }

  private var sceneAccess: SceneAccess? {
    guard scenePhase == .active, let sceneID,
      store.receivedSharesAreCurrent(context, in: sceneID),
      let revision = store.appLock.ownerSceneRevision(sceneID)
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
          ProgressView("Opening image…")
        case .loaded(let owner, let image) where owner == access:
          ScrollView([.horizontal, .vertical]) {
            Image(decorative: image, scale: 1)
              .resizable()
              .scaledToFit()
              .frame(maxWidth: .infinity, maxHeight: .infinity)
              .padding()
          }
        case .loaded, .unavailable:
          Text("Shared image is unavailable.")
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
    .task(id: access) {
      guard let access, !didStart, !Task.isCancelled else { return }
      didStart = true
      await load(with: access)
    }
    .onChange(of: access) { previous, _ in
      if previous != nil, didStart { state = .unavailable }
    }
    .onDisappear { state = .unavailable }
  }

  private func load(with access: SceneAccess) async {
    guard !Task.isCancelled, sceneAccess == access else { return }
    state = .loading
    do {
      let bytes: Data
      switch source {
      case .folder(let file, let parent):
        bytes = try await store.receivedShareImage(
          file, in: share, parent: parent, context: context, scene: access.scene,
          revision: access.revision)
      case .direct(let file):
        guard let revision = store.appLock.activeSceneRevision(access.scene) else { return }
        bytes = try await store.readReceivedShareCopy(
          file, share: share, context: context, scene: access.scene, revision: revision)
      }
      guard !Task.isCancelled, sceneAccess == access else { return }
      let worker = Task.detached { () -> DecodedImage? in
        guard !Task.isCancelled, let image = FileThumbnailImage.decodeSharedStillImage(bytes) else {
          return nil
        }
        return DecodedImage(bitmap: image)
      }
      let result = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
      guard !Task.isCancelled, sceneAccess == access else { return }
      state = result.map { .loaded(access, $0.bitmap) } ?? .unavailable
    } catch {
      guard !Task.isCancelled, sceneAccess == access else { return }
      state = .failed(receivedShareTransferNotice(error) ?? "The shared file could not be opened.")
    }
  }

}
