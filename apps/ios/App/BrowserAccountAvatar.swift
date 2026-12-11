import SwiftUI
import UIKit

/// Matches the Files header's account monogram and optional server photo.
struct BrowserAccountAvatar: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunTheme) private var theme
  @State private var loaded: LoadedPhoto?
  let accent: Color

  private struct Request: Equatable {
    let generation: UUID
    let scene: AppLockSceneState.ID
    let sceneRevision: UUID
    let photoRevision: UUID
  }

  private struct LoadedPhoto {
    let request: Request
    let photo: AccountInformationPhoto?
  }

  private var request: Request? {
    guard !store.isUITest, store.selectedAccount != nil, store.contentIsReady,
      !store.recoveryRequired, !store.recoveryInProgress, scenePhase == .active, let sceneID,
      let revision = store.appLock.ownerSceneRevision(sceneID)
    else { return nil }
    return Request(
      generation: store.contextGeneration, scene: sceneID, sceneRevision: revision,
      photoRevision: store.accountPhotoRevision)
  }

  var body: some View {
    let current = request
    let queryable = store.loading ? nil : current
    Group {
      if let current, let loaded, loaded.request == current, let photo = loaded.photo {
        Image(decorative: photo.bitmap, scale: 1)
          .resizable()
          .scaledToFill()
      } else if let account = store.selectedAccount {
        let initial =
          account.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
          .first.map { String($0).uppercased() } ?? "?"
        Canvas { context, size in
          let font = UIFont.systemFont(ofSize: 13, weight: .semibold)
          let width = (initial as NSString).size(withAttributes: [.font: font]).width
          let scale = min(1, size.width / max(1, width))
          context.draw(
            Text(verbatim: initial)
              .font(.system(size: font.pointSize * scale, weight: .semibold))
              .foregroundColor(Color(uiColor: .label)),
            at: CGPoint(x: size.width / 2, y: size.height / 2))
        }
        .accessibilityHidden(true)
      } else {
        Image(systemName: "person")
          .font(.system(size: 13, weight: .semibold))
      }
    }
    .frame(width: 28, height: 28)
    .background(theme.surface, in: Circle())
    .foregroundStyle(Color(uiColor: .label))
    .clipShape(Circle())
    .overlay { Circle().strokeBorder(accent, lineWidth: 1) }
    .frame(width: 44, height: 44)
    .contentShape(Rectangle())
    .task(id: queryable) {
      guard !Task.isCancelled else { return }
      if loaded?.request != current { loaded = nil }
      guard let queryable, loaded?.request != queryable, let context = store.searchContext()
      else { return }
      do {
        let photo = try await store.accountInformationPhoto(
          context, in: queryable.scene, revision: queryable.sceneRevision)
        guard !Task.isCancelled, request == queryable else { return }
        loaded = LoadedPhoto(request: queryable, photo: photo)
      } catch {
        // The monogram remains available when this server has no readable photo.
        guard !Task.isCancelled, request == queryable else { return }
        loaded = LoadedPhoto(request: queryable, photo: nil)
      }
    }
    .onDisappear { loaded = nil }
  }
}
