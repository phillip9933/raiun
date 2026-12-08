import RaiunCore
import SwiftUI

@MainActor
struct ProjectSpaceCreationHost: View {
  let access: ProjectSpaceCreationAccess
  let onClose: (ProjectSpaceCreationSheet.CloseReason) -> Void

  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @State private var state: ProjectSpaceCreationSheet.Phase = .checkingPermission
  @State private var task: Task<Void, Never>?

  var body: some View {
    ProjectSpaceCreationSheet(
      context: access.context, state: state, windowIsCurrent: scenePhase == .active,
      isCurrent: { _ in store.projectSpaceCreationIsCurrent(access) },
      reviewedName: { try? ProjectSpaceCreationClient.normalizedName($0) },
      onCreate: create, onVerify: verify, onClearWarning: clearWarning, onClose: finish
    )
    .task {
      guard state == .checkingPermission else { return }
      run { try await store.prepareProjectSpaceCreation(access) }
    }
    .onChange(of: store.projectSpaceCreationIsCurrent(access)) { _, current in
      if !current { retire() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { retire() }
    }
    .onDisappear { retire() }
  }

  private func create(_ name: String) {
    guard state == .ready, task == nil, store.projectSpaceCreationIsCurrent(access) else { return }
    state = .creating
    run { try await store.createProjectSpace(name, access: access) }
  }

  private func verify(_ attemptID: UUID) {
    guard state == .awaitingDiscovery(attemptID), task == nil,
      store.projectSpaceCreationIsCurrent(access)
    else { return }
    state = .verifying(attemptID)
    run { try await store.verifyProjectSpaceCreation(access, attemptID: attemptID) }
  }

  private func clearWarning(_ attemptID: UUID) {
    guard state == .unconfirmed(attemptID), task == nil, store.projectSpaceCreationIsCurrent(access)
    else { return }
    do {
      state = try store.clearEarlierProjectSpaceWarning(access, attemptID: attemptID)
    } catch {
      state = .unconfirmed(attemptID)
    }
  }

  private func run(
    _ operation: @escaping @MainActor () async throws -> ProjectSpaceCreationSheet.Phase
  ) {
    guard task == nil, scenePhase == .active, store.projectSpaceCreationIsCurrent(access)
    else { return }
    task = Task { @MainActor in
      defer { task = nil }
      do {
        let result = try await operation()
        guard !Task.isCancelled, store.projectSpaceCreationIsCurrent(access) else { return }
        state = result
      } catch {
        guard !Task.isCancelled, store.projectSpaceCreationIsCurrent(access) else { return }
        if case .verifying(let attemptID) = state {
          state = .awaitingDiscovery(attemptID)
        } else {
          state = .failed
        }
      }
    }
  }

  private func retire() {
    access.close()
    task?.cancel()
  }

  private func finish(_ reason: ProjectSpaceCreationSheet.CloseReason) {
    retire()
    onClose(reason)
  }
}
