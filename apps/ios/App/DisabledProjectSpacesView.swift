import RaiunCore
import SwiftUI
import UIKit

struct DisabledProjectSpacesButton: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var access: DisabledProjectSpacesAccess?
  @State private var restoredAccess: DisabledProjectSpacesAccess?

  var body: some View {
    Button("Disabled Spaces", systemImage: "archivebox") {
      guard scenePhase == .active, let sceneID else { return }
      access = store.disabledProjectSpacesAccess(in: sceneID)
    }
    .disabled(scenePhase != .active || store.loading)
    .accessibilityIdentifier("files.locations.disabled-spaces")
    .sheet(item: $access, onDismiss: refreshActiveSpaces) { access in
      DisabledProjectSpacesView(access: access) { restoredAccess = access }
    }
  }

  private func refreshActiveSpaces() {
    guard let restoredAccess else { return }
    self.restoredAccess = nil
    Task { await store.refreshProjectSpacesAfterLifecycle(restoredAccess) }
  }
}

struct DisabledProjectSpacesAccess: Identifiable, Sendable {
  let context: AccountSearchContext
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let admission: AppLockController.Admission

  var id: UUID { context.id }
}

private struct DisabledProjectSpacesView: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.raiunTheme) private var theme
  @State private var request = UUID()
  @State private var status: Status = .loading
  @State private var closed = false
  @State private var restoreChoice: DisabledProjectSpace?
  @State private var restoreTask: Task<Void, Never>?
  @State private var restoreNotice: LocalizedStringKey?
  @State private var restoreRequiresRefresh = false
  let access: DisabledProjectSpacesAccess
  let didRestore: @MainActor () -> Void

  private enum Status {
    case loading
    case available([DisabledProjectSpace])
    case denied
    case failed
  }

  private var current: Bool {
    !closed && scenePhase == .active && sceneID == access.scene
      && store.disabledProjectSpacesIsCurrent(access)
  }

  var body: some View {
    NavigationStack {
      List {
        if current {
          Section {
            Text(verbatim: access.context.account.displayName)
              .font(.subheadline)
              .foregroundStyle(theme.mutedText)
              .raiunSettingsRowSurface()
          }
          if let restoreNotice {
            Text(restoreNotice).fixedSize(horizontal: false, vertical: true)
          }
          if restoreTask != nil { ProgressView("Enabling Space…") }
          inventory
        }
      }
      .scrollContentBackground(.hidden)
      .background(theme.canvas)
      .privacySensitive()
      .navigationTitle("Disabled Spaces")
      .navigationBarTitleDisplayMode(.inline)
      .opaqueNavigationBarOnModernIOS()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close") { withdraw() } }
        if current {
          ToolbarItem(placement: .confirmationAction) {
            Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
              .disabled(restoreTask != nil)
          }
        }
      }
    }
    .confirmationDialog(
      "Enable project Space?",
      isPresented: Binding(
        get: { restoreChoice != nil }, set: { if !$0 { restoreChoice = nil } }),
      titleVisibility: .visible, presenting: restoreChoice
    ) { project in
      Button("Enable Space") { restore(project) }
      Button("Cancel", role: .cancel) {}
    } message: { project in
      Text(
        "Enable \(project.name) for \(access.context.account.displayName)? People who already have access can open it again."
      )
    }
    .task(id: request) { await load(request) }
    .onChange(of: current, initial: true) { _, isCurrent in if !isCurrent { withdraw() } }
    .onReceive(store.appLock.objectWillChange) { _ in if !current { withdraw() } }
    .onDisappear { clear() }
  }

  @ViewBuilder private var inventory: some View {
    switch status {
    case .loading:
      ProgressView("Looking for disabled Spaces…")
    case .available(let spaces):
      if spaces.isEmpty {
        ContentUnavailableView("No disabled Spaces", systemImage: "archivebox")
          .listRowBackground(Color.clear)
      } else {
        Section {
          ForEach(spaces, id: \.listIdentifier) { space in
            projectRow(space).raiunSettingsRowSurface()
          }
        }
      }
    case .failed:
      ContentUnavailableView("Couldn’t load disabled Spaces", systemImage: "exclamationmark.circle")
        .listRowBackground(Color.clear)
    case .denied:
      ContentUnavailableView("The server denied access to disabled Spaces", systemImage: "lock")
        .listRowBackground(Color.clear)
    }
  }

  private func projectRow(_ space: DisabledProjectSpace) -> some View {
    HStack {
      Label {
        Text(verbatim: space.name).fixedSize(horizontal: false, vertical: true)
      } icon: {
        Image(systemName: "archivebox").accessibilityHidden(true)
      }
      Spacer(minLength: 8)
      Menu {
        Button("Enable Space", systemImage: "arrow.uturn.backward") {
          guard canRestore(space) else { return }
          restoreChoice = space
        }
      } label: {
        Image(systemName: "ellipsis")
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(Rectangle())
      }
      .accessibilityLabel("Space actions")
      .disabled(restoreTask != nil || restoreRequiresRefresh)
    }
  }

  private func canRestore(_ space: DisabledProjectSpace) -> Bool {
    guard current, restoreTask == nil, !restoreRequiresRefresh,
      case .available(let spaces) = status
    else { return false }
    return spaces.contains { row in
      row.id.utf8.elementsEqual(space.id.utf8)
        && row.name.utf8.elementsEqual(space.name.utf8)
        && row.rootItemID.utf8.elementsEqual(space.rootItemID.utf8)
        && row.davRoot.absoluteString.utf8.elementsEqual(space.davRoot.absoluteString.utf8)
    }
  }

  private func restore(_ space: DisabledProjectSpace) {
    guard canRestore(space) else { return }
    restoreChoice = nil
    restoreNotice = nil
    restoreTask = Task {
      defer { restoreTask = nil }
      do {
        try await store.restoreDisabledProjectSpace(space, access: access)
        guard current, !Task.isCancelled else { return }
        didRestore()
        restoreNotice = "Space enabled."
        refresh()
      } catch {
        guard current, !Task.isCancelled else { return }
        restoreRequiresRefresh = true
        restoreNotice =
          (error as? ProjectSpaceLifecycleError) == .outcomeUncertain
          ? "Update result unknown. Refresh the Space list before trying again."
          : "Couldn’t enable this Space. Refresh the list before trying again."
      }
    }
  }

  private func refresh() {
    if restoreRequiresRefresh { restoreNotice = nil }
    restoreRequiresRefresh = false
    restoreChoice = nil
    status = .loading
    request = UUID()
  }

  private func load(_ expectedRequest: UUID) async {
    guard current, expectedRequest == request else { return }
    do {
      let spaces = try await store.listDisabledProjectSpaces(access)
      guard current, expectedRequest == request, !Task.isCancelled else { return }
      status = .available(spaces)
    } catch {
      guard current, expectedRequest == request, !Task.isCancelled else { return }
      status = (error as? CloudError) == .http(403) ? .denied : .failed
    }
  }

  private func withdraw() {
    guard !closed else { return }
    clear()
    dismiss()
  }

  private func clear() {
    closed = true
    restoreChoice = nil
    restoreNotice = nil
    restoreTask?.cancel()
    status = .loading
  }
}

extension DisabledProjectSpace {
  fileprivate var listIdentifier: Data { Data(id.utf8) }
}

extension AppStore {
  func disabledProjectSpacesAccess(in scene: AppLockSceneState.ID) -> DisabledProjectSpacesAccess? {
    guard !isUITest, let context = searchContext(),
      let revision = appLock.ownerSceneRevision(scene),
      let admission = try? appLock.captureAdmission()
    else { return nil }
    let access = DisabledProjectSpacesAccess(
      context: context, scene: scene, sceneRevision: revision, admission: admission)
    return disabledProjectSpacesIsCurrent(access) ? access : nil
  }

  func disabledProjectSpacesIsCurrent(_ access: DisabledProjectSpacesAccess) -> Bool {
    let account = access.context.account
    return !isUITest && searchContextIsCurrent(access.context)
      && selectedAccount?.id.utf8.elementsEqual(account.id.utf8) == true
      && selectedAccount?.server.absoluteString.utf8.elementsEqual(
        account.server.absoluteString.utf8) == true
      && selectedAccount?.username.utf8.elementsEqual(account.username.utf8) == true
      && appLock.accepts(access.admission)
      && appLock.ownerSceneRevision(access.scene) == access.sceneRevision
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
  }

  func listDisabledProjectSpaces(_ access: DisabledProjectSpacesAccess) async throws
    -> [DisabledProjectSpace]
  {
    let requireCurrent: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard self.disabledProjectSpacesIsCurrent(access) else { throw CancellationError() }
    }
    try requireCurrent()
    let account = access.context.account
    let authorization = try await credential(account)
    try requireCurrent()
    let client = DisabledProjectSpaceClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    let rows = try await checkedSearchResult(context: access.context) {
      try await client.list(credential: authorization) { try await requireCurrent() }
    }
    try requireCurrent()
    return rows
  }

  func restoreDisabledProjectSpace(
    _ space: DisabledProjectSpace, access: DisabledProjectSpacesAccess
  ) async throws {
    try await performProjectSpaceLifecycle(spaceID: space.id, access: access) {
      client, credential, requireCurrent in
      try await client.restore(space, credential: credential, requireCurrent: requireCurrent)
    }
  }

  func projectSpaceDisableIsCurrent(
    _ space: CloudSpace, access: DisabledProjectSpacesAccess
  ) -> Bool {
    space.isProject == true && disabledProjectSpacesIsCurrent(access)
      && spaces.contains { current in
        current.isProject == true && current.id.utf8.elementsEqual(space.id.utf8)
          && current.name.utf8.elementsEqual(space.name.utf8)
          && current.rootItemID.utf8.elementsEqual(space.rootItemID.utf8)
          && current.davRoot.absoluteString.utf8.elementsEqual(space.davRoot.absoluteString.utf8)
      }
  }

  func disableProjectSpace(_ space: CloudSpace, access: DisabledProjectSpacesAccess) async throws {
    try await performProjectSpaceLifecycle(
      spaceID: space.id, access: access,
      targetIsCurrent: { self.projectSpaceDisableIsCurrent(space, access: access) },
      perform: { client, credential, requireCurrent in
        try await client.disable(space, credential: credential, requireCurrent: requireCurrent)
      })
  }

  func refreshProjectSpacesAfterLifecycle(_ access: DisabledProjectSpacesAccess) async {
    guard disabledProjectSpacesIsCurrent(access) else { return }
    await refreshSpaces()
  }

  private func performProjectSpaceLifecycle(
    spaceID: String, access: DisabledProjectSpacesAccess,
    targetIsCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
    perform: @escaping @Sendable (
      DisabledProjectSpaceClient, AccessCredential, @escaping @Sendable () async throws -> Void
    ) async throws -> Void
  ) async throws {
    let requireCurrent: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard self.disabledProjectSpacesIsCurrent(access), targetIsCurrent() else {
        throw CancellationError()
      }
    }
    try requireCurrent()
    let account = access.context.account
    let operationKey = [Data(account.id.utf8), Data(spaceID.utf8)]
    guard activeProjectSpaceEdits.insert(operationKey).inserted else {
      throw ProjectSpaceEditAccessError.unavailable
    }
    defer { activeProjectSpaceEdits.remove(operationKey) }
    let authorization = try await credential(account)
    try requireCurrent()
    let client = DisabledProjectSpaceClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    try await networkMutation(
      {
        try await perform(client, authorization) { try await requireCurrent() }
      }, onRetired: { _ in ProjectSpaceLifecycleError.outcomeUncertain })
    guard disabledProjectSpacesIsCurrent(access) else {
      throw ProjectSpaceLifecycleError.outcomeUncertain
    }
  }
}
