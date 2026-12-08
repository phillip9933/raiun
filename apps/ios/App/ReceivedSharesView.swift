import RaiunCore
import SwiftUI

struct ReceivedSharesView: View {
  let context: AccountSearchContext

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var reloadID = UUID()
  @State private var status: Status = .loading

  private enum Status {
    case loading, loaded([ReceivedShare]), failed
  }

  private struct Request: Equatable, Sendable {
    let reloadID: UUID
    let scene: AppLockSceneState.ID?
  }

  private var currentScene: AppLockSceneState.ID? {
    guard scenePhase == .active, let sceneID,
      store.receivedSharesAreCurrent(context, in: sceneID)
    else { return nil }
    return sceneID
  }

  var body: some View {
    let request = Request(reloadID: reloadID, scene: currentScene)
    NavigationStack {
      List {
        if request.scene != nil {
          Section {
            Text(verbatim: context.account.displayName).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.account.server.host ?? "")
              .foregroundStyle(RaiunTheme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.account.username)
              .foregroundStyle(RaiunTheme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityLabel("User: \(context.account.username)")
          }
          inventory
        } else {
          Text("Shared items are unavailable.")
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .privacySensitive()
      .opaqueNavigationBarOnModernIOS()
      .navigationTitle("Shared with me")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") {
            reloadID = UUID()
            status = .loading
            dismiss()
          }
        }
        ToolbarItem(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise") {
            status = .loading
            reloadID = UUID()
          }
          .disabled(request.scene == nil)
        }
      }
    }
    .task(id: request) { await load(request) }
  }

  @ViewBuilder private var inventory: some View {
    switch status {
    case .loading:
      ProgressView("Checking shared items…")
    case .failed:
      Text("Shared items could not be loaded.")
        .fixedSize(horizontal: false, vertical: true)
    case .loaded(let rows):
      if rows.isEmpty {
        Text("The server returned no shared items.")
          .fixedSize(horizontal: false, vertical: true)
      }
      ForEach(rows) { row in
        Label {
          VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: row.name)
            if row.isHidden { Text("Hidden").font(.subheadline) }
          }
          .fixedSize(horizontal: false, vertical: true)
        } icon: {
          Image(systemName: row.isFolder ? "folder" : "doc")
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(row.isFolder ? Text("Folder") : Text("File"))
      }
    }
  }

  private func load(_ request: Request) async {
    guard !Task.isCancelled, request.reloadID == reloadID else { return }
    status = .loading
    guard let scene = request.scene else { return }
    do {
      let rows = try await store.receivedShares(context, in: scene)
      guard canPublish(request, in: scene) else { return }
      status = .loaded(
        rows.sorted {
          let order = $0.name.localizedStandardCompare($1.name)
          if order == .orderedSame { return $0.id.lexicographicallyPrecedes($1.id) }
          return order == .orderedAscending
        })
    } catch {
      guard canPublish(request, in: scene) else { return }
      status = .failed
    }
  }

  private func canPublish(_ request: Request, in scene: AppLockSceneState.ID) -> Bool {
    !Task.isCancelled && request.reloadID == reloadID && currentScene == scene
  }
}

extension AppStore {
  func receivedSharesAreCurrent(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID
  ) -> Bool {
    !isUITest && appLock.sceneIsActive(scene) && searchContextIsCurrent(context)
  }

  func receivedShares(_ context: AccountSearchContext, in scene: AppLockSceneState.ID) async throws
    -> [ReceivedShare]
  {
    try Task.checkCancellation()
    guard receivedSharesAreCurrent(context, in: scene) else { throw CancellationError() }
    let admission = try appLock.captureAdmission()
    let account = context.account
    let authorization = try await credential(account)
    try requireReceivedShares(context, in: scene, admission: admission)
    let client = ReceivedSharesClient(
      account: CloudAccount(id: account.id, server: account.server, displayName: account.displayName))
    let rows = try await checkedSearchResult(context: context) {
      try await client.list(credential: authorization) {
        try await self.requireReceivedShares(context, in: scene, admission: admission)
      }
    }
    try requireReceivedShares(context, in: scene, admission: admission)
    return rows
  }

  private func requireReceivedShares(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID,
    admission: AppLockController.Admission
  ) throws {
    try appLock.require(admission)
    guard receivedSharesAreCurrent(context, in: scene) else { throw CancellationError() }
  }
}
