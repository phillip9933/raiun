import RaiunCore
import SwiftUI

struct ProjectSpaceActionsMenu: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var disableReview: DisableReview?
  @State private var disabledAccess: DisabledProjectSpacesAccess?
  let space: CloudSpace
  let edit: @MainActor (ProjectSpaceEditField) -> Void

  private struct DisableReview: Identifiable {
    let space: CloudSpace
    let access: DisabledProjectSpacesAccess
    var id: UUID { access.id }
  }

  var body: some View {
    Menu {
      Button("Rename Space", systemImage: "pencil") { edit(.name) }
      Button("Edit description", systemImage: "text.alignleft") { edit(.description) }
      if space.presentation?.totalBytes != nil {
        Button("Edit storage limit", systemImage: "externaldrive") { edit(.quota) }
      }
      Button("Disable Space", systemImage: "archivebox", role: .destructive) {
        guard scenePhase == .active, let sceneID,
          let access = store.disabledProjectSpacesAccess(in: sceneID),
          store.projectSpaceDisableIsCurrent(space, access: access)
        else { return }
        disableReview = DisableReview(space: space, access: access)
      }
    } label: {
      Image(systemName: "ellipsis")
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
    .accessibilityLabel("Space actions")
    .accessibilityIdentifier("files.location.actions.\(space.id)")
    .disabled(scenePhase != .active || store.loading || store.recoveryRequired)
    .sheet(item: $disableReview, onDismiss: refreshAfterDisable) { review in
      ProjectSpaceDisableSheet(space: review.space, access: review.access) {
        disabledAccess = review.access
      }
    }
  }

  private func refreshAfterDisable() {
    guard let disabledAccess else { return }
    self.disabledAccess = nil
    Task { await store.refreshProjectSpacesAfterLifecycle(disabledAccess) }
  }
}

private struct ProjectSpaceDisableSheet: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.raiunTheme) private var theme
  @State private var task: Task<Void, Never>?
  @State private var result: LocalizedStringKey?
  @State private var closed = false
  let space: CloudSpace
  let access: DisabledProjectSpacesAccess
  let didDisable: @MainActor () -> Void

  private var current: Bool {
    !closed && scenePhase == .active && sceneID == access.scene
      && store.projectSpaceDisableIsCurrent(space, access: access)
  }

  var body: some View {
    NavigationStack {
      Form {
        if current {
          Section("Project Space") {
            Text(verbatim: space.name).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: access.context.account.displayName)
              .foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
            if let result {
              Text(result).fixedSize(horizontal: false, vertical: true)
            } else if task != nil {
              ProgressView("Disabling Space…")
            } else {
              Text(
                "Members will lose access while this Space is disabled. Its files will stay in the Space."
              )
              .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
      }
      .scrollContentBackground(.hidden)
      .background(theme.canvas)
      .privacySensitive()
      .navigationTitle("Disable Space")
      .navigationBarTitleDisplayMode(.inline)
      .opaqueNavigationBarOnModernIOS()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(result == nil ? "Cancel" : "Close") { withdraw() }
        }
        if current && result == nil {
          ToolbarItem(placement: .confirmationAction) {
            Button("Disable", role: .destructive, action: submit)
              .disabled(task != nil)
              .accessibilityIdentifier("project-space-disable.confirm")
          }
        }
      }
    }
    .onChange(of: current, initial: true) { _, isCurrent in if !isCurrent { withdraw() } }
    .onReceive(store.appLock.objectWillChange) { _ in if !current { withdraw() } }
    .onDisappear { clear() }
  }

  private func submit() {
    guard current, task == nil, result == nil else { return }
    task = Task {
      defer { task = nil }
      do {
        try await store.disableProjectSpace(space, access: access)
        guard current, !Task.isCancelled else { return }
        result = "Space disabled."
        didDisable()
      } catch {
        guard current, !Task.isCancelled else { return }
        result =
          (error as? ProjectSpaceLifecycleError) == .outcomeUncertain
          ? "Update result unknown. Refresh the Space list before trying again."
          : "Couldn’t disable this Space. Refresh the list before trying again."
      }
    }
  }

  private func withdraw() {
    guard !closed else { return }
    clear()
    dismiss()
  }

  private func clear() {
    closed = true
    task?.cancel()
  }
}
