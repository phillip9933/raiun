import RaiunCore
import SwiftUI
import UIKit

struct DisabledProjectSpacesButton: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var access: DisabledProjectSpacesAccess?

  var body: some View {
    Button("Disabled Spaces", systemImage: "archivebox") {
      guard scenePhase == .active, let sceneID else { return }
      access = store.disabledProjectSpacesAccess(in: sceneID)
    }
    .disabled(scenePhase != .active || store.loading)
    .accessibilityIdentifier("files.locations.disabled-spaces")
    .sheet(item: $access) { DisabledProjectSpacesView(access: $0) }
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
  let access: DisabledProjectSpacesAccess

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
            Button("Refresh", systemImage: "arrow.clockwise") {
              status = .loading
              request = UUID()
            }
          }
        }
      }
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
          ForEach(spaces, id: \.id) { space in
            Label {
              Text(verbatim: space.name).fixedSize(horizontal: false, vertical: true)
            } icon: {
              Image(systemName: "archivebox").accessibilityHidden(true)
            }
            .raiunSettingsRowSurface()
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
    status = .loading
  }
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
}
