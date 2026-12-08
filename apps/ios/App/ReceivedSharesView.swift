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
    case loading
    case loaded([ReceivedShare])
    case failed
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
        if row.isFolder {
          NavigationLink {
            ReceivedShareFolderView(context: context, share: row, location: .root)
          } label: {
            ReceivedShareRow(name: row.name, isFolder: true, isHidden: row.isHidden)
          }
        } else {
          ReceivedShareRow(name: row.name, isFolder: false, isHidden: row.isHidden)
        }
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

private struct ReceivedShareRow: View {
  let name: String
  let isFolder: Bool
  var isHidden = false

  var body: some View {
    Label {
      VStack(alignment: .leading, spacing: 4) {
        Text(verbatim: name)
        if isHidden { Text("Hidden").font(.subheadline) }
      }
      .fixedSize(horizontal: false, vertical: true)
    } icon: {
      Image(systemName: isFolder ? "folder" : "doc").accessibilityHidden(true)
    }
    .accessibilityElement(children: .combine)
    .accessibilityValue(isFolder ? Text("Folder") : Text("File"))
  }
}

private struct ReceivedShareFolderView: View {
  let context: AccountSearchContext
  let share: ReceivedShare
  let location: Location

  enum Location {
    case root
    case descendant(
      ReceivedShareDescendant, parent: ReceivedShareDescendant?, name: String)
  }

  private var folderName: String {
    switch location {
    case .root: share.name
    case .descendant(_, _, let name): name
    }
  }

  private var folderHandle: ReceivedShareDescendant? {
    switch location {
    case .root: nil
    case .descendant(let handle, _, _): handle
    }
  }

  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var refreshID = UUID()
  @State private var status: Status = .loading

  private enum Status {
    case loading
    case loaded([ReceivedShareNavigableEntry])
    case failed
  }

  private struct Request: Equatable, Sendable {
    let refreshID: UUID
    let sceneID: AppLockSceneState.ID?
  }

  private var currentScene: AppLockSceneState.ID? {
    guard scenePhase == .active, let sceneID,
      store.receivedSharesAreCurrent(context, in: sceneID)
    else { return nil }
    return sceneID
  }

  var body: some View {
    let request = Request(refreshID: refreshID, sceneID: currentScene)
    List {
      if request.sceneID == nil {
        Text("Shared items are unavailable.").fixedSize(horizontal: false, vertical: true)
      } else {
        switch status {
        case .loading:
          ProgressView("Checking shared folder…")
        case .failed:
          Text("Shared folder could not be opened.").fixedSize(horizontal: false, vertical: true)
        case .loaded(let rows):
          if rows.isEmpty {
            Text("The server returned no items in this folder.")
              .fixedSize(horizontal: false, vertical: true)
          }
          ForEach(rows, id: \.id) { row in
            if let child = row.descendant {
              NavigationLink {
                ReceivedShareFolderView(
                  context: context, share: share,
                  location: .descendant(child, parent: folderHandle, name: row.entry.name))
              } label: {
                ReceivedShareRow(name: row.entry.name, isFolder: true)
              }
            } else if let file = row.textPreview {
              NavigationLink {
                ReceivedShareTextPreviewView(
                  context: context, share: share, parent: folderHandle, file: file,
                  filename: row.entry.name)
              } label: {
                ReceivedShareRow(name: row.entry.name, isFolder: false)
              }
            } else {
              ReceivedShareRow(name: row.entry.name, isFolder: row.entry.isFolder)
            }
          }
        }
      }
    }
    .task(id: request) { await load(request) }
    .privacySensitive()
    .opaqueNavigationBarOnModernIOS()
    .navigationTitle(request.sceneID == nil ? Text("Shared with me") : Text(verbatim: folderName))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Button("Refresh", systemImage: "arrow.clockwise") {
          status = .loading
          refreshID = UUID()
        }
        .disabled(request.sceneID == nil)
      }
    }
  }

  private func load(_ request: Request) async {
    guard !Task.isCancelled, request.refreshID == refreshID else { return }
    status = .loading
    guard let scene = request.sceneID else { return }
    do {
      let rows: [ReceivedShareNavigableEntry]
      switch location {
      case .root:
        rows = try await store.receivedShareFolder(share, context: context, in: scene)
      case .descendant(let child, let parent, _):
        rows = try await store.receivedShareFolder(
          share, parent: parent, opening: child, context: context, in: scene)
      }
      guard canPublish(request) else { return }
      status = .loaded(rows)
    } catch {
      guard canPublish(request) else { return }
      status = .failed
    }
  }

  private func canPublish(_ request: Request) -> Bool {
    !Task.isCancelled && request.refreshID == refreshID && currentScene == request.sceneID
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
    try await withReceivedShareClient(context, in: scene) { client, credential, requireCurrent in
      try await client.list(credential: credential, requireCurrent: requireCurrent)
    }
  }

  func receivedShareFolder(
    _ folder: ReceivedShare, context: AccountSearchContext, in scene: AppLockSceneState.ID
  ) async throws -> [ReceivedShareNavigableEntry] {
    try await withReceivedShareClient(context, in: scene) { client, credential, requireCurrent in
      try await client.browseNavigableFolder(
        folder, credential: credential, requireCurrent: requireCurrent)
    }
  }

  func receivedShareFolder(
    _ share: ReceivedShare, parent: ReceivedShareDescendant?,
    opening child: ReceivedShareDescendant,
    context: AccountSearchContext, in scene: AppLockSceneState.ID
  ) async throws -> [ReceivedShareNavigableEntry] {
    try await withReceivedShareClient(context, in: scene) { client, credential, requireCurrent in
      try await client.browseNavigableFolder(
        share, parent: parent, opening: child, credential: credential,
        requireCurrent: requireCurrent)
    }
  }

  func receivedShareText(
    _ file: ReceivedShareTextFile, in share: ReceivedShare, parent: ReceivedShareDescendant?,
    context: AccountSearchContext, scene: AppLockSceneState.ID
  ) async throws -> String {
    try await withReceivedShareClient(context, in: scene) { client, credential, requireCurrent in
      try await client.previewText(
        file, in: share, parent: parent, credential: credential, requireCurrent: requireCurrent)
    }
  }

  private func withReceivedShareClient<Result: Sendable>(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID,
    perform: @escaping @Sendable (
      ReceivedSharesClient, AccessCredential, @Sendable () async throws -> Void
    ) async throws -> Result
  ) async throws -> Result {
    try Task.checkCancellation()
    guard receivedSharesAreCurrent(context, in: scene),
      let sceneRevision = appLock.activeSceneRevision(scene)
    else { throw CancellationError() }
    let admission = try appLock.captureAdmission()
    let account = context.account
    let authorization = try await credential(account)
    try requireReceivedShares(context, in: scene, revision: sceneRevision, admission: admission)
    let client = ReceivedSharesClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    let rows = try await checkedSearchResult(context: context) {
      try await perform(client, authorization) {
        try await self.requireReceivedShares(
          context, in: scene, revision: sceneRevision, admission: admission)
      }
    }
    try requireReceivedShares(context, in: scene, revision: sceneRevision, admission: admission)
    return rows
  }

  private func requireReceivedShares(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID,
    admission: AppLockController.Admission
  ) throws {
    try appLock.require(admission)
    guard receivedSharesAreCurrent(context, in: scene),
      appLock.activeSceneRevision(scene) == revision
    else { throw CancellationError() }
  }
}
