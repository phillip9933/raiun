import CoreGraphics
import Foundation
import RaiunCore
import SwiftUI
import UIKit

struct ServerDrawingPreview: View {
  let target: FileActionsTarget
  let refresh: UUID
  let isCurrent: @MainActor () -> Bool

  @EnvironmentObject private var store: AppStore
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @State private var request: Request?
  @State private var preview: Preview = .loading

  private struct Scope: Equatable {
    let target: UUID
    let scene: AppLockSceneState.ID
    let sceneRevision: UUID
    let connection: UUID
    let signIn: UUID
    let refresh: UUID
  }

  private struct Request {
    let id = UUID()
    let scope: Scope
  }

  private enum Preview {
    case loading, unavailable
    case raster(CGImage)
  }

  private var scope: Scope? {
    guard scenePhase == .active, isCurrent(), target.isCurrent(in: store), let sceneID,
      let revision = store.appLock.ownerSceneRevision(sceneID)
    else { return nil }
    return Scope(
      target: target.id, scene: sceneID, sceneRevision: revision,
      connection: store.browsingConnectionRevision, signIn: store.browserSignInRevision,
      refresh: refresh)
  }

  var body: some View {
    let scope = self.scope
    let activeRequest = request.flatMap { $0.scope == scope ? $0 : nil }
    Section {
      if activeRequest != nil {
        switch preview {
        case .loading:
          ProgressView().accessibilityLabel("Preview drawing")
          Button("Cancel", role: .cancel, action: clear)
        case .unavailable:
          Text("This server did not provide a drawing preview.")
            .fixedSize(horizontal: false, vertical: true)
          Button("Close", action: clear)
        case .raster(let image):
          Image(uiImage: UIImage(cgImage: image))
            .resizable()
            .scaledToFit()
            .accessibilityLabel(Text(verbatim: target.item.name))
          Button("Close", action: clear)
        }
      } else if let scope {
        Button("Preview drawing") {
          guard self.scope == scope, request == nil else { return }
          preview = .loading
          request = Request(scope: scope)
        }
        .accessibilityIdentifier("document-apps.preview-drawing")
      }
    }
    .task(id: activeRequest?.id) { if let activeRequest { await load(activeRequest) } }
    .onChange(of: scope) { _, _ in clear() }
    .onDisappear(perform: clear)
  }

  private func load(_ request: Request) async {
    guard admitted(request) else { return }
    do {
      let data = try await store.loadDrawingPreview(for: target, scene: request.scope.scene)
      guard admitted(request) else { return }
      guard let data else {
        preview = .unavailable
        return
      }
      let work = Task.detached(priority: .utility) { () -> CGImage? in
        Task.isCancelled ? nil : FileThumbnailImage.decodeDrawingPreview(data)
      }
      let image = await withTaskCancellationHandler {
        await work.value
      } onCancel: {
        work.cancel()
      }
      guard admitted(request) else { return }
      preview = image.map(Preview.raster) ?? .unavailable
    } catch is CancellationError {
      if admitted(request) { clear() }
    } catch {
      if admitted(request) { preview = .unavailable }
    }
  }

  private func admitted(_ candidate: Request) -> Bool {
    !Task.isCancelled && scope == candidate.scope && request?.id == candidate.id
  }

  private func clear() {
    request = nil
    preview = .loading
  }
}

extension AppStore {
  func loadDrawingPreview(for target: FileActionsTarget, scene: AppLockSceneState.ID) async throws
    -> Data?
  {
    guard !Task.isCancelled, serverDocumentAppsTargetIsCurrent(target),
      FileThumbnailClient.supportsDrawingPreview(target.item, in: target.space),
      let revision = appLock.ownerSceneRevision(scene)
    else { throw CancellationError() }
    let saved = target.session.account
    let admission = try appLock.captureAdmission()
    let connection = browsingConnectionRevision
    let signIn = browserSignInRevision
    let check: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard self.appLock.accepts(admission), self.appLock.ownerSceneRevision(scene) == revision,
        self.serverDocumentAppsTargetIsCurrent(target),
        self.browsingConnectionRevision == connection,
        self.browserSignInRevision == signIn
      else { throw CancellationError() }
    }
    let (item, space) = (target.item, target.space)
    let connectionTransport = browsingTransport(saved, admission: admission, requireCurrent: check)
    let metadata = connectionTransport.forFolderReads(at: item.url.deletingLastPathComponent())
    let thumbnail = try connectionTransport.forDrawingThumbnail(for: item, in: space)
    let client = FileThumbnailClient(account: makeClient(saved).account, transport: thumbnail)
    let authorization = try await credential(saved)
    try check()
    let bytes = try await network {
      try await client.drawingPreview(
        for: item, in: space, credential: authorization, metadataTransport: metadata
      ) {
        try await check()
      }
    }
    try check()
    return bytes
  }
}
