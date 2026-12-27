import RaiunCore
import SwiftUI

@MainActor
struct FileCheckFolderLink: View {
  let item: CloudItem
  let scene: AppLockSceneState.ID?
  let isCurrent: @MainActor @Sendable () -> Bool
  let onLocated: @MainActor () -> Void

  @EnvironmentObject private var store: AppStore
  @State private var locating: Task<Void, Never>?
  @State private var failed = false

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Button("Show in folder", systemImage: "folder") {
        guard locating == nil, isCurrent() else { return }
        failed = false
        locating = Task {
          defer { locating = nil }
          do {
            try await store.locateFileCheckMatch(item, scene: scene, isCurrent: isCurrent)
            onLocated()
          } catch is CancellationError {
            return
          } catch {
            if isCurrent() { failed = true }
          }
        }
      }
      .buttonStyle(.borderless)
      .frame(minHeight: 44)
      .disabled(locating != nil)
      .accessibilityLabel("Show \(item.name) in folder")
      if locating != nil {
        ProgressView("Checking the file’s location…")
      } else if failed {
        Text("The file’s current folder could not be verified.").font(.caption)
      }
    }
    .onDisappear { locating?.cancel() }
  }
}

extension AppStore {
  func locateFileCheckMatch(
    _ item: CloudItem, scene: AppLockSceneState.ID?,
    isCurrent: @escaping @MainActor @Sendable () -> Bool
  ) async throws {
    try Task.checkCancellation()
    guard isCurrent(), !isUITest, !item.isFolder, !item.isEncryptedBoundary,
      let context = searchContext(), let space = selectedSpace, let scene,
      let revision = appLock.ownerSceneRevision(scene)
    else { throw CancellationError() }
    let admission = try appLock.captureAdmission()
    let check: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard isCurrent(), self.searchContextIsCurrent(context),
        self.appLock.accepts(admission), self.appLock.ownerSceneRevision(scene) == revision
      else { throw CancellationError() }
    }
    let transport = browsingTransport(context.account, admission: admission, requireCurrent: check)
    let hydrator = SearchHydrator(
      account: makeClient(context.account).account, transport: transport)
    let authorization = try await credential(context.account)
    try check()
    let location = try await checkedSearchResult(context: context) {
      try await hydrator.resolveOrdinaryFile(
        id: item.id, url: item.url, in: space, credential: authorization)
    }
    try check()
    guard FileVersionsContext.sameSource(location.item, item) else {
      throw SearchHydrationError.staleResource
    }
    if folder.map({ FileVersionsContext.sameURL($0, location.parentFolder) }) != true {
      try installSearchLocation(location, context: context)
    }
  }
}
