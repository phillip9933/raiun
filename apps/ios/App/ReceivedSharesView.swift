import RaiunCore
import SwiftUI
import UIKit

struct ReceivedSharesView: View {
  @Environment(\.raiunTheme) private var theme
  let context: AccountSearchContext
  let showsClose: Bool

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var reloadID = UUID()
  @State private var status: Status = .loading
  @State private var pendingVisibility: VisibilityChange?
  @State private var activeVisibility: VisibilityChange?
  @State private var showHidden = false
  @State private var selectedRootDetails: RootDetailsSelection?
  @AppStorage(BrowserFileLayout.storageKey) private var layout = BrowserFileLayout.list

  init(context: AccountSearchContext, showsClose: Bool = true) {
    self.context = context
    self.showsClose = showsClose
  }

  private enum Status {
    case loading
    case loaded(Request, [ReceivedShare])
    case failed
    case changingVisibility
    case visibilityUncertain
    case visibilityFailed
  }

  private struct Request: Equatable, Sendable {
    let reloadID: UUID
    let scene: AppLockSceneState.ID?
    let sceneRevision: UUID?
    let appLockIdentity: UUID
  }

  private struct RootDetailsSelection: Identifiable {
    let id = UUID()
    let reloadID: UUID
    let scene: AppLockSceneState.ID
    let sceneRevision: UUID
    let appLockIdentity: UUID
    let entryID: Data
  }

  private struct VisibilityChange: Identifiable, Sendable {
    let id = UUID()
    let row: ReceivedShare
    let scene: AppLockSceneState.ID
    let sceneRevision: UUID
    let appLockIdentity: UUID
    let reloadID: UUID
  }

  private var currentScene: AppLockSceneState.ID? {
    guard scenePhase == .active, let sceneID,
      store.receivedSharesAreCurrent(context, in: sceneID)
    else { return nil }
    return sceneID
  }

  private var currentSceneRevision: UUID? {
    guard let scene = currentScene else { return nil }
    return store.appLock.activeSceneRevision(scene)
  }

  var body: some View {
    let request = Request(
      reloadID: reloadID, scene: currentScene, sceneRevision: currentSceneRevision,
      appLockIdentity: store.appLock.presentationIdentity)
    presentation(request)
      .task(id: request) { await load(request) }
      .task(id: activeVisibility?.id) {
        if let activeVisibility { await changeVisibility(activeVisibility) }
      }
      .alert(
        "Change folder visibility?",
        isPresented: Binding(
          get: { pendingVisibility != nil }, set: { if !$0 { pendingVisibility = nil } }),
        presenting: pendingVisibility
      ) { change in
        Button(visibilityLabel(for: change.row)) { confirmVisibility(change) }
        Button("Cancel", role: .cancel) {}
      } message: { change in
        Text("Change visibility for \(change.row.name) on your account?")
      }
      .onChange(of: currentScene) { _, scene in
        if scene == nil {
          selectedRootDetails = nil
          clearVisibility()
          showHidden = false
          status = .loading
        }
      }
      .onChange(of: reloadID) { _, _ in selectedRootDetails = nil }
      .sheet(item: $selectedRootDetails) { selection in
        if let details = currentRootDetails(selection) {
          ReceivedShareDetailsView(name: details.name, isFolder: false, size: nil)
        } else {
          Text("Shared items are unavailable.")
            .fixedSize(horizontal: false, vertical: true)
            .padding()
            .privacySensitive()
        }
      }
      .onReceive(store.appLock.objectWillChange) { _ in selectedRootDetails = nil }
      .onDisappear {
        selectedRootDetails = nil
        clearVisibility()
      }
  }

  @ViewBuilder private func presentation(_ request: Request) -> some View {
    if showsClose {
      NavigationStack { content(request) }
    } else {
      content(request)
    }
  }

  private func content(_ request: Request) -> some View {
    List {
      if request.scene != nil {
        if UIDevice.current.userInterfaceIdiom != .phone {
          Section {
            Text(verbatim: context.account.displayName).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.account.server.host ?? "")
              .foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.account.username)
              .foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityLabel("User: \(context.account.username)")
          }
        }
        inventory(request)
      } else {
        Text("Shared items are unavailable.")
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
    .background {
      if showsClose && request.scene != nil {
        RaiunWallpaperCanvas()
      } else if request.scene == nil {
        theme.canvas
      }
    }
    .privacySensitive()
    .modifier(ReceivedSharesSheetNavigationBar(enabled: showsClose))
    .navigationTitle("Shared with me")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if showsClose {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") {
            reloadID = UUID()
            status = .loading
            clearVisibility()
            dismiss()
          }
        }
      }
      ToolbarItemGroup(placement: .primaryAction) {
        Button("Refresh", systemImage: "arrow.clockwise") {
          pendingVisibility = nil
          status = .loading
          reloadID = UUID()
        }
        .disabled(request.scene == nil || activeVisibility != nil)
        ReceivedShareLayoutControl(
          layout: $layout, enabled: request.scene != nil && activeVisibility == nil,
          identifier: "received-shares.layout")
      }
    }
  }

  @ViewBuilder private func inventory(_ request: Request) -> some View {
    switch status {
    case .loading:
      ProgressView("Checking shared items…")
    case .failed:
      Text("Shared items could not be loaded.")
        .fixedSize(horizontal: false, vertical: true)
    case .changingVisibility:
      ProgressView("Updating folder visibility…")
    case .visibilityUncertain:
      Text(
        "The visibility change could not be confirmed. Refresh shared items before trying again."
      )
      .fixedSize(horizontal: false, vertical: true)
    case .visibilityFailed:
      Text("The folder could not be verified. Refresh shared items and try again.")
        .fixedSize(horizontal: false, vertical: true)
    case .loaded(let loadedRequest, let rows) where loadedRequest == request:
      let hasHiddenFolders = rows.contains { $0.isFolder && $0.isHidden }
      let displayed = rows.filter { showHidden || !$0.isFolder || !$0.isHidden }
      if hasHiddenFolders {
        Toggle("Show hidden folders", isOn: $showHidden)
      }
      if rows.isEmpty {
        Text("The server returned no shared items.")
          .fixedSize(horizontal: false, vertical: true)
      } else if displayed.isEmpty {
        Text("No visible shared items.")
          .fixedSize(horizontal: false, vertical: true)
      }
      if !store.receivedShareTransfersAreAvailable,
        displayed.contains(where: \.canPrepareDirectFile)
      {
        Text(
          "Shared file actions are unavailable while Wi-Fi routing or a client certificate is enabled."
        )
        .fixedSize(horizontal: false, vertical: true)
      }
      ReceivedShareItems(items: displayed, layout: layout) { row in
        if row.isFolder {
          NavigationLink {
            ReceivedShareFolderView(context: context, share: row, location: .root)
          } label: {
            ReceivedShareRow(name: row.name, isFolder: true, isHidden: row.isHidden, layout: layout)
          }
          .contextMenu {
            if row.canChangeVisibility {
              Button(visibilityLabel(for: row), systemImage: row.isHidden ? "eye" : "eye.slash") {
                presentVisibility(row)
              }
            }
          }
        } else {
          directFileRow(row)
            .contextMenu {
              Button("Details", systemImage: "info.circle") {
                presentRootDetails(for: row.id, request: request)
              }
            }
        }
      }
    case .loaded:
      ProgressView("Checking shared items…")
    }
  }

  @ViewBuilder private func directFileRow(_ row: ReceivedShare) -> some View {
    if row.canPrepareDirectFile && store.receivedShareTransfersAreAvailable {
      NavigationLink {
        ReceivedShareDirectFileView(context: context, share: row)
      } label: {
        ReceivedShareRow(name: row.name, isFolder: false, isHidden: row.isHidden, layout: layout)
      }
    } else {
      ReceivedShareRow(name: row.name, isFolder: false, isHidden: row.isHidden, layout: layout)
    }
  }

  private func load(_ request: Request) async {
    guard !Task.isCancelled, request.reloadID == reloadID else { return }
    selectedRootDetails = nil
    status = .loading
    guard let scene = request.scene, request.sceneRevision != nil,
      currentSceneRevision == request.sceneRevision,
      store.appLock.presentationIdentity == request.appLockIdentity
    else { return }
    do {
      let rows = try await store.receivedShares(context, in: scene)
      guard canPublish(request, in: scene) else { return }
      publish(rows, request: request)
    } catch {
      guard canPublish(request, in: scene) else { return }
      status = .failed
    }
  }

  private func canPublish(_ request: Request, in scene: AppLockSceneState.ID) -> Bool {
    !Task.isCancelled && request.reloadID == reloadID && request.scene == scene
      && request.sceneRevision == currentSceneRevision
      && request.appLockIdentity == store.appLock.presentationIdentity && currentScene == scene
  }

  private func publish(_ rows: [ReceivedShare], request: Request) {
    status = .loaded(
      request,
      rows.sorted {
        let order = $0.name.localizedStandardCompare($1.name)
        if order == .orderedSame { return $0.id.lexicographicallyPrecedes($1.id) }
        return order == .orderedAscending
      })
  }

  private func presentRootDetails(for entryID: Data, request: Request) {
    guard let scene = request.scene, canPublish(request, in: scene),
      let revision = request.sceneRevision,
      case .loaded(let loadedRequest, let rows) = status,
      loadedRequest == request
    else { return }
    guard let row = rootDetailsRow(for: entryID, in: rows) else { return }
    selectedRootDetails = RootDetailsSelection(
      reloadID: request.reloadID, scene: scene, sceneRevision: revision,
      appLockIdentity: request.appLockIdentity, entryID: row.id)
  }

  private func currentRootDetails(_ selection: RootDetailsSelection) -> ReceivedShare? {
    guard currentScene == selection.scene,
      reloadID == selection.reloadID,
      currentSceneRevision == selection.sceneRevision,
      store.appLock.presentationIdentity == selection.appLockIdentity,
      case .loaded(let loadedRequest, let rows) = status,
      loadedRequest.reloadID == selection.reloadID,
      loadedRequest.scene == selection.scene,
      loadedRequest.sceneRevision == selection.sceneRevision,
      loadedRequest.appLockIdentity == selection.appLockIdentity
    else { return nil }
    return rootDetailsRow(for: selection.entryID, in: rows)
  }

  private func rootDetailsRow(for id: Data, in rows: [ReceivedShare]) -> ReceivedShare? {
    let matches = rows.filter { $0.id == id }
    guard matches.count == 1, let match = matches.first, !match.isFolder else { return nil }
    return match
  }

  private func visibilityLabel(for row: ReceivedShare) -> LocalizedStringKey {
    row.isHidden ? "Unhide folder" : "Hide folder"
  }

  private func presentVisibility(_ row: ReceivedShare) {
    guard row.canChangeVisibility, activeVisibility == nil, let scene = currentScene,
      let revision = store.appLock.activeSceneRevision(scene)
    else { return }
    pendingVisibility = VisibilityChange(
      row: row, scene: scene, sceneRevision: revision,
      appLockIdentity: store.appLock.presentationIdentity, reloadID: reloadID)
  }

  private func confirmVisibility(_ change: VisibilityChange) {
    guard activeVisibility == nil, visibilityIsCurrent(change) else { return }
    pendingVisibility = nil
    status = .changingVisibility
    activeVisibility = change
  }

  private func changeVisibility(_ change: VisibilityChange) async {
    defer {
      if activeVisibility?.id == change.id {
        if case .changingVisibility = status { status = .visibilityUncertain }
        activeVisibility = nil
      }
    }
    guard activeVisibility?.id == change.id, visibilityIsCurrent(change) else { return }
    do {
      let rows = try await store.setReceivedShareHidden(
        !change.row.isHidden, for: change.row, context: context,
        in: change.scene, sceneRevision: change.sceneRevision)
      guard activeVisibility?.id == change.id, visibilityIsCurrent(change) else { return }
      publish(
        rows,
        request: Request(
          reloadID: change.reloadID, scene: change.scene,
          sceneRevision: change.sceneRevision,
          appLockIdentity: change.appLockIdentity))
    } catch {
      guard activeVisibility?.id == change.id, visibilityIsCurrent(change) else { return }
      status =
        (error as? ReceivedShareVisibilityError) == .outcomeUncertain
        ? .visibilityUncertain : .visibilityFailed
    }
  }

  private func visibilityIsCurrent(_ change: VisibilityChange) -> Bool {
    !Task.isCancelled && currentScene == change.scene && change.reloadID == reloadID
      && store.appLock.activeSceneRevision(change.scene) == change.sceneRevision
      && store.appLock.presentationIdentity == change.appLockIdentity
  }

  private func clearVisibility() {
    pendingVisibility = nil
    activeVisibility = nil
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
  @Environment(\.raiunTheme) private var theme
  @Environment(\.raiunCompactNavigationMenu) private var openMenu
  @AppStorage(BrowserFileLayout.storageKey) private var layout = BrowserFileLayout.list
  @State private var refreshID = UUID()
  @State private var status: Status = .loading
  @State private var selectedDetails: DetailsSelection?
  @State private var selectedTransfer: TransferSelection?
  @State private var observedSceneRevision: UUID?
  @State private var observedAppLockIdentity: UUID?

  private enum Status {
    case loading
    case loaded(Request, ReceivedShareFolderListing)
    case failed(LocalizedStringKey)
  }

  private struct TransferSelection: Identifiable {
    let operation: ReceivedShareTransferView.Operation
    let scene: AppLockSceneState.ID
    let admission: AppLockController.Admission
    var id: UUID { operation.id }
  }

  private struct Request: Equatable, Sendable {
    let refreshID: UUID
    let sceneID: AppLockSceneState.ID?
    let sceneRevision: UUID?
    let appLockIdentity: UUID
    let connectionRevision: UUID
  }

  private struct DetailsSelection: Identifiable {
    let id = UUID()
    let refreshID: UUID
    let sceneID: AppLockSceneState.ID
    let sceneRevision: UUID
    let entryID: Data
    let name: String
    let isFolder: Bool
    let size: Int64?
    let appLockIdentity: UUID
  }

  private var currentScene: AppLockSceneState.ID? {
    guard scenePhase == .active, let sceneID,
      store.receivedSharesAreCurrent(context, in: sceneID)
    else { return nil }
    return sceneID
  }

  private var currentSceneRevision: UUID? {
    guard let scene = currentScene else { return nil }
    return store.appLock.activeSceneRevision(scene)
  }

  var body: some View {
    let request = Request(
      refreshID: refreshID, sceneID: currentScene, sceneRevision: observedSceneRevision,
      appLockIdentity: observedAppLockIdentity ?? store.appLock.presentationIdentity,
      connectionRevision: store.browsingConnectionRevision)
    List {
      if request.sceneID == nil {
        Text("Shared items are unavailable.").fixedSize(horizontal: false, vertical: true)
      } else {
        switch status {
        case .loading:
          ProgressView("Checking shared folder…")
        case .failed(let message):
          Text(message).fixedSize(horizontal: false, vertical: true)
        case .loaded(let loadedRequest, let listing) where loadedRequest == request:
          if !store.receivedShareTransfersAreAvailable {
            Text(
              "Shared folder transfers are unavailable while Wi-Fi routing or a client certificate is enabled."
            )
            .fixedSize(horizontal: false, vertical: true)
          }
          if listing.rows.isEmpty {
            Text("The server returned no items in this folder.")
              .fixedSize(horizontal: false, vertical: true)
          }
          ReceivedShareItems(items: listing.rows, layout: layout) { row in
            childRow(row)
              .contextMenu { rowActions(for: row, request: request) }
          }
        case .loaded:
          ProgressView("Checking shared folder…")
        }
      }
    }
    .task(id: request) { await load(request) }
    .sheet(item: $selectedTransfer) { selection in
      ReceivedShareTransferView(
        operation: selection.operation, context: context, share: share, destinationName: folderName,
        owner: selection.scene, admission: selection.admission,
        onUploaded: { refreshID = UUID() })
    }
    .sheet(item: $selectedDetails) { details in
      if detailsAreCurrent(details) {
        ReceivedShareDetailsView(
          name: details.name, isFolder: details.isFolder, size: details.size)
      } else {
        Text("Shared items are unavailable.")
          .fixedSize(horizontal: false, vertical: true)
          .padding()
          .privacySensitive()
      }
    }
    .onChange(of: currentScene) { _, scene in
      if scene == nil { selectedDetails = nil }
      observedSceneRevision = currentSceneRevision
      observedAppLockIdentity = store.appLock.presentationIdentity
    }
    .onChange(of: refreshID) { _, _ in selectedDetails = nil }
    .onAppear {
      observedSceneRevision = currentSceneRevision
      observedAppLockIdentity = store.appLock.presentationIdentity
    }
    .onReceive(store.appLock.objectWillChange) { _ in
      selectedDetails = nil
      let revision = currentSceneRevision
      let identity = store.appLock.presentationIdentity
      guard observedSceneRevision != revision || observedAppLockIdentity != identity else { return }
      observedSceneRevision = revision
      observedAppLockIdentity = identity
      status = .loading
    }
    .onDisappear { selectedDetails = nil }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
    .background {
      if request.sceneID != nil {
        RaiunWallpaperCanvas()
      } else {
        theme.canvas
      }
    }
    .privacySensitive()
    .modifier(RaiunDestinationBarAppearance(enabled: openMenu != nil))
    .modifier(ReceivedSharesSheetNavigationBar(enabled: openMenu == nil))
    .navigationTitle(request.sceneID == nil ? Text("Shared with me") : Text(verbatim: folderName))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
        if store.receivedShareTransfersAreAvailable,
          case .loaded(let loaded, let listing) = status, loaded == request,
          let folder = listing.uploadFolder
        {
          Button("Upload file", systemImage: "square.and.arrow.up") {
            presentTransfer(.upload(UUID(), folder), request: request)
          }
        }
        Button("Refresh", systemImage: "arrow.clockwise") {
          status = .loading
          refreshID = UUID()
        }
        .disabled(request.sceneID == nil)
        ReceivedShareLayoutControl(
          layout: $layout, enabled: request.sceneID != nil,
          identifier: "received-share-folder.layout")
      }
    }
  }

  private func load(_ request: Request) async {
    guard !Task.isCancelled, request.refreshID == refreshID else { return }
    status = .loading
    guard let scene = request.sceneID, request.sceneRevision != nil,
      currentSceneRevision == request.sceneRevision,
      request.appLockIdentity == store.appLock.presentationIdentity
    else { return }
    do {
      let listing: ReceivedShareFolderListing
      switch location {
      case .root:
        listing = try await store.receivedShareFolderActions(share, context: context, in: scene)
      case .descendant(let child, let parent, _):
        listing = try await store.receivedShareFolderActions(
          share, parent: parent, opening: child, context: context, in: scene)
      }
      guard canPublish(request) else { return }
      status = .loaded(request, listing)
    } catch {
      guard canPublish(request) else { return }
      status = .failed(receivedShareTransferNotice(error) ?? "Shared folder could not be opened.")
    }
  }

  private func canPublish(_ request: Request) -> Bool {
    !Task.isCancelled && request.refreshID == refreshID && currentScene == request.sceneID
      && currentSceneRevision == request.sceneRevision
      && store.browsingConnectionRevision == request.connectionRevision
      && store.appLock.presentationIdentity == request.appLockIdentity
  }

  @ViewBuilder private func childRow(_ row: ReceivedShareNavigableEntry) -> some View {
    if let child = row.descendant {
      NavigationLink {
        ReceivedShareFolderView(
          context: context, share: share,
          location: .descendant(child, parent: folderHandle, name: row.entry.name))
      } label: {
        ReceivedShareRow(name: row.entry.name, isFolder: true, layout: layout)
      }
    } else if let file = row.textPreview {
      NavigationLink {
        ReceivedShareTextPreviewView(
          context: context, share: share, source: .folder(file, parent: folderHandle),
          filename: row.entry.name)
      } label: {
        ReceivedShareRow(
          name: row.entry.name, isFolder: false, size: row.entry.size, layout: layout)
      }
    } else if let file = row.imagePreview {
      NavigationLink {
        ReceivedShareImagePreviewView(
          context: context, share: share, source: .folder(file, parent: folderHandle),
          filename: row.entry.name)
      } label: {
        ReceivedShareRow(
          name: row.entry.name, isFolder: false, size: row.entry.size, layout: layout)
      }
    } else if store.receivedShareTransfersAreAvailable, let file = row.transferableFile,
      ReceivedSharePDFPreviewView.canOpen(file)
    {
      NavigationLink {
        ReceivedSharePDFPreviewView(context: context, share: share, file: file)
      } label: {
        ReceivedShareRow(
          name: row.entry.name, isFolder: false, size: row.entry.size, layout: layout)
      }
    } else {
      ReceivedShareRow(
        name: row.entry.name, isFolder: row.entry.isFolder, size: row.entry.size,
        layout: layout)
    }
  }

  @ViewBuilder private func rowActions(
    for row: ReceivedShareNavigableEntry, request: Request
  ) -> some View {
    Button("Details", systemImage: "info.circle") { presentDetails(row, request: request) }
    if store.receivedShareTransfersAreAvailable, let file = row.transferableFile,
      OCNoteExport.OrdinaryDestination.supports(file.name)
    {
      Button("Save a copy to Files", systemImage: "square.and.arrow.down") {
        presentTransfer(.save(UUID(), file), request: request)
      }
    }
  }

  private func presentTransfer(_ operation: ReceivedShareTransferView.Operation, request: Request) {
    guard store.receivedShareTransfersAreAvailable, canPublish(request),
      let scene = request.sceneID, selectedTransfer == nil,
      let admission = try? store.appLock.captureAdmission()
    else { return }
    selectedTransfer = TransferSelection(operation: operation, scene: scene, admission: admission)
  }

  private func presentDetails(_ row: ReceivedShareNavigableEntry, request: Request) {
    guard canPublish(request), let scene = request.sceneID,
      let revision = request.sceneRevision,
      case .loaded(let loadedRequest, let listing) = status,
      loadedRequest == request
    else { return }
    let matchingRows = listing.rows.filter { $0.entry.id == row.entry.id }
    guard matchingRows.count == 1, let currentRow = matchingRows.first else { return }
    selectedDetails = DetailsSelection(
      refreshID: refreshID, sceneID: scene, sceneRevision: revision,
      entryID: currentRow.entry.id, name: currentRow.entry.name,
      isFolder: currentRow.entry.isFolder, size: currentRow.entry.size,
      appLockIdentity: request.appLockIdentity)
  }

  private func detailsAreCurrent(_ details: DetailsSelection) -> Bool {
    guard currentScene == details.sceneID,
      refreshID == details.refreshID,
      currentSceneRevision == details.sceneRevision,
      store.appLock.presentationIdentity == details.appLockIdentity,
      case .loaded(let loadedRequest, let listing) = status,
      loadedRequest.refreshID == details.refreshID,
      loadedRequest.sceneID == details.sceneID,
      loadedRequest.sceneRevision == details.sceneRevision,
      loadedRequest.appLockIdentity == details.appLockIdentity
    else { return false }
    return listing.rows.filter { $0.entry.id == details.entryID }.count == 1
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

  func setReceivedShareHidden(
    _ hidden: Bool, for share: ReceivedShare, context: AccountSearchContext,
    in scene: AppLockSceneState.ID, sceneRevision: UUID
  ) async throws -> [ReceivedShare] {
    guard share.canChangeVisibility else { throw ReceivedShareVisibilityError.unavailable }
    return try await withReceivedShareClient(context, in: scene, sceneRevision: sceneRevision) {
      client, credential, requireCurrent in
      try await client.setHidden(
        hidden, for: share, credential: credential, requireCurrent: requireCurrent)
    }
  }

  func receivedShareFolderActions(
    _ share: ReceivedShare, parent: ReceivedShareDescendant? = nil,
    opening child: ReceivedShareDescendant? = nil,
    context: AccountSearchContext, in scene: AppLockSceneState.ID
  ) async throws -> ReceivedShareFolderListing {
    let includeUpload = receivedShareTransfersAreAvailable
    return try await withReceivedShareClient(context, in: scene) {
      client, credential, requireCurrent in
      try await client.browseFolderActions(
        share, parent: parent, opening: child, includeUpload: includeUpload, credential: credential,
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

  func receivedShareImage(
    _ file: ReceivedShareImageFile, in share: ReceivedShare,
    parent: ReceivedShareDescendant?, context: AccountSearchContext,
    scene: AppLockSceneState.ID, revision: UUID
  ) async throws -> Data {
    guard appLock.ownerSceneRevision(scene) == revision else { throw CancellationError() }
    let bytes = try await withReceivedShareClient(context, in: scene) {
      client, credential, requireCurrent in
      try await client.previewImage(file, in: share, parent: parent, credential: credential) {
        try await requireCurrent()
        guard await self.appLock.ownerSceneRevision(scene) == revision
        else { throw CancellationError() }
      }
    }
    guard !Task.isCancelled, appLock.ownerSceneRevision(scene) == revision
    else { throw CancellationError() }
    return bytes
  }

  func withReceivedShareClient<Result: Sendable>(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID,
    sceneRevision expectedRevision: UUID? = nil,
    transferOnly: Bool = false,
    perform: @escaping @Sendable (
      ReceivedSharesClient, AccessCredential, @Sendable () async throws -> Void
    ) async throws -> Result
  ) async throws -> Result {
    try Task.checkCancellation()
    guard receivedSharesAreCurrent(context, in: scene),
      let sceneRevision = appLock.activeSceneRevision(scene),
      expectedRevision == nil || expectedRevision == sceneRevision,
      !transferOnly || receivedShareTransfersAreAvailable
    else { throw CancellationError() }
    let admission = try appLock.captureAdmission()
    let routeRevision = transferOnly ? browsingConnectionRevision : nil
    let noCellular = transferOnly && browsingDisallowsCellular
    let account = context.account
    let authorization = try await credential(account)
    try requireReceivedShares(
      context, in: scene, revision: sceneRevision, admission: admission,
      routeRevision: routeRevision)
    let client = ReceivedSharesClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName),
      disallowsCellular: noCellular)
    let rows = try await checkedSearchResult(context: context) {
      try await perform(client, authorization) {
        try await self.requireReceivedShares(
          context, in: scene, revision: sceneRevision, admission: admission,
          routeRevision: routeRevision)
      }
    }
    try requireReceivedShares(
      context, in: scene, revision: sceneRevision, admission: admission,
      routeRevision: routeRevision)
    return rows
  }

  private func requireReceivedShares(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID,
    admission: AppLockController.Admission, routeRevision: UUID?
  ) throws {
    try appLock.require(admission)
    guard receivedSharesAreCurrent(context, in: scene),
      routeRevision == nil || routeRevision == browsingConnectionRevision,
      appLock.activeSceneRevision(scene) == revision,
      selectedAccount?.id.utf8.elementsEqual(context.account.id.utf8) == true,
      selectedAccount?.server.absoluteString.utf8.elementsEqual(
        context.account.server.absoluteString.utf8) == true
    else { throw CancellationError() }
  }
}

private struct ReceivedSharesSheetNavigationBar: ViewModifier {
  let enabled: Bool

  func body(content: Content) -> some View {
    if enabled {
      content.opaqueNavigationBarOnModernIOS()
    } else {
      content
    }
  }
}
