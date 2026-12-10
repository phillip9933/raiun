import RaiunCore
import SwiftUI

@MainActor
private final class ScanPickerMutationAdmission {
  private let store: AppStore
  private let scope: ScanDestinationScope
  private let parentID: UUID
  private(set) var isWithdrawn = false

  init(store: AppStore, scope: ScanDestinationScope, parentID: UUID) {
    self.store = store
    self.scope = scope
    self.parentID = parentID
  }

  func requireCurrent(for parentID: UUID) throws {
    try Task.checkCancellation()
    guard !isWithdrawn, self.parentID == parentID,
      store.scanDestinationScopeIsCurrent(scope)
    else { throw CancellationError() }
  }

  func withdraw() { isWithdrawn = true }
}

struct ScanDestinationPicker: View {
  enum Mode: Equatable {
    case scan
    case cameraBackup
    case folderBackup

    var canCreateFolder: Bool { self == .folderBackup }
    var title: LocalizedStringKey {
      switch self {
      case .scan: "Choose scan destination"
      case .cameraBackup: "Choose backup destination"
      case .folderBackup: "Choose backup destination"
      }
    }
    var confirmTitle: LocalizedStringKey {
      switch self {
      case .scan: "Scan in this folder"
      case .cameraBackup: "Back up in this folder"
      case .folderBackup: "Use this folder"
      }
    }
    var unavailable: LocalizedStringKey {
      switch self {
      case .scan: "Scan destination is unavailable."
      case .cameraBackup: "Camera backup destination is unavailable."
      case .folderBackup: "Backup destination is unavailable."
      }
    }
  }

  let scope: ScanDestinationScope
  var mode: Mode = .scan
  var embedded = false
  let onChoose: (ChosenScanDestination) -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var trail: [ScanFolderCandidate] = []
  @State private var rows: [ScanFolderCandidate] = []
  @State private var loadedLevel: UUID?
  @State private var loading = true
  @State private var failed = false
  @State private var failureMessage: LocalizedStringKey?
  @State private var confirming: Task<Void, Never>?
  @State private var creationTask: Task<Void, Never>?
  @State private var mutationAdmission: ScanPickerMutationAdmission?
  @State private var refreshTask: Task<Void, Never>?
  @State private var newFolderName = ""
  @State private var creating = false
  @State private var withdrawn = false
  @State private var loadRevision = UUID()
  @State private var refreshRevision = UUID()

  private var location: ScanFolderCandidate? { trail.last }
  private var busy: Bool { confirming != nil || creating }
  private var locationLoaded: Bool { !loading && !failed && loadedLevel == location?.id }
  private var current: Bool {
    !withdrawn && phase == .active && sceneID == scope.scene
      && store.scanDestinationScopeIsCurrent(scope)
  }

  var body: some View {
    Group {
      if embedded {
        navigationContent
      } else {
        NavigationStack { navigationContent }
      }
    }
    .privacySensitive()
    .task(id: location?.id) { await load(location) }
    .onChange(of: current) { _, value in
      if !value {
        withdraw()
        dismiss()
      }
    }
    .onChange(of: location?.id) { _, _ in
      mutationAdmission?.withdraw()
      mutationAdmission = nil
      loadRevision = UUID()
      refreshTask?.cancel()
      refreshRevision = UUID()
    }
    .onDisappear { withdraw() }
  }

  private var navigationContent: some View {
    List {
      if current {
        accountSection
        folderSection
      } else {
        Text(mode.unavailable)
      }
    }
    .navigationTitle(mode.title)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
    }
    .safeAreaInset(edge: .bottom) {
      Button(mode.confirmTitle, action: confirm)
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(!current || location == nil || loading || failed || busy)
        .accessibilityIdentifier("scan.destination.confirm")
        .frame(maxWidth: .infinity)
        .padding()
        .background(.bar)
    }
  }

  private var accountSection: some View {
    Section("Account") {
      Text(verbatim: scope.session.account.displayName)
    }
  }

  private var folderSection: some View {
    Section(location == nil ? "Spaces" : "Folders") {
      if let location {
        Text(verbatim: location.name).font(.headline)
        Button("Up one folder", systemImage: "arrow.up") {
          trail.removeLast()
          failed = false
        }
        .disabled(busy)
      }
      if mode.canCreateFolder, location != nil {
        createFolderControls
      }
      if loading || loadedLevel != location?.id {
        ProgressView("Checking folders…")
      } else if rows.isEmpty && !failed {
        Text(location == nil ? "No ordinary Spaces are available." : "No folders are available.")
      } else {
        ForEach(rows) { row in
          Button {
            trail.append(row)
            failed = false
          } label: {
            Label {
              Text(verbatim: row.name)
            } icon: {
              Image(systemName: "folder")
            }
          }
          .disabled(busy)
        }
      }
      if failed {
        Text(failureMessage ?? "This destination could not be verified. Choose a different folder.")
        Button("Refresh") { refresh() }
          .disabled(!current || busy)
      }
    }
  }

  private var createFolderControls: some View {
    VStack(alignment: .leading, spacing: 10) {
      TextField("Folder name", text: $newFolderName)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .disabled(!current || !locationLoaded || busy)
        .accessibilityIdentifier("backup.destination.new-folder-name")
      Button {
        createFolder()
      } label: {
        HStack {
          if creating { ProgressView().controlSize(.small) }
          Text("Create folder")
        }
      }
      .disabled(
        !current || location == nil || !locationLoaded || busy
          || newFolderName
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      )
      .accessibilityIdentifier("backup.destination.create-folder")
    }
  }

  private func load(_ folder: ScanFolderCandidate?) async {
    guard current else { return }
    let revision = UUID()
    loadRevision = revision
    loading = true
    rows = []
    do {
      let result: [ScanFolderCandidate]
      if let folder {
        result = try await store.scanDestinationFolders(in: folder, scope: scope)
      } else {
        result = try store.scanDestinationRoots(scope)
      }
      guard !Task.isCancelled, current, loadRevision == revision,
        location?.id == folder?.id
      else { return }
      rows = result
      failed = false
      failureMessage = nil
    } catch {
      guard !Task.isCancelled, current, loadRevision == revision,
        location?.id == folder?.id
      else { return }
      failed = true
      failureMessage = nil
    }
    loadedLevel = folder?.id
    loading = false
  }

  private func refresh() {
    guard current, !busy else { return }
    refreshTask?.cancel()
    failed = false
    failureMessage = nil
    loading = true
    let folder = location
    let revision = UUID()
    refreshRevision = revision
    refreshTask = Task { @MainActor in
      defer {
        if refreshRevision == revision { refreshTask = nil }
      }
      await load(folder)
    }
  }

  private func createFolder() {
    guard current, let parent = location, mode.canCreateFolder, !busy else { return }
    let name = newFolderName
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    guard locationLoaded, loadedLevel == parent.id else { return }
    creating = true
    failed = false
    failureMessage = nil
    creationTask = Task { @MainActor in
      defer { creating = false }
      defer {
        mutationAdmission?.withdraw()
        mutationAdmission = nil
        creationTask = nil
      }
      do {
        guard current, location?.id == parent.id, locationLoaded,
          loadedLevel == parent.id, !Task.isCancelled
        else { throw CancellationError() }
        let admission = ScanPickerMutationAdmission(
          store: store, scope: scope, parentID: parent.id)
        mutationAdmission = admission
        let requireCurrent: @Sendable () async throws -> Void = {
          try await MainActor.run { try admission.requireCurrent(for: parent.id) }
        }
        try await requireCurrent()
        guard current, location?.id == parent.id, loadedLevel == parent.id,
          locationLoaded, !Task.isCancelled
        else { throw CancellationError() }
        _ = try await store.createBackupPickerFolder(
          name: name, in: parent, scope: scope, requireCurrent: requireCurrent)
        try Task.checkCancellation()
        try await requireCurrent()
        guard current, location?.id == parent.id else { return }
        newFolderName = ""
        await load(parent)
      } catch {
        guard current, !Task.isCancelled else { return }
        failed = true
        if let creationError = error as? VerifiedFolderCreationError,
          creationError == .outcomeUncertain
        {
          failureMessage =
            "The folder may have been created. Refresh this location before trying again."
        } else {
          failureMessage = "This folder could not be created. Refresh and try again."
        }
      }
    }
  }

  private func withdraw() {
    guard !withdrawn else { return }
    withdrawn = true
    loadRevision = UUID()
    refreshRevision = UUID()
    mutationAdmission?.withdraw()
    mutationAdmission = nil
    confirming?.cancel()
    creationTask?.cancel()
    refreshTask?.cancel()
  }

  private func confirm() {
    guard current, let folder = location, confirming == nil, !creating else { return }
    confirming = Task { @MainActor in
      defer { confirming = nil }
      do {
        let choice = try await store.chooseScanDestination(folder, scope: scope)
        guard !Task.isCancelled, current, location?.id == folder.id else { return }
        onChoose(choice)
        if mode != .cameraBackup || embedded { dismiss() }
      } catch {
        if !Task.isCancelled, current { failed = true }
      }
    }
  }
}

/// Settings owns one sheet so choosing a folder never races a second presentation.
struct CameraBackupSettingsFlow: View {
  let scope: ScanDestinationScope
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var phase
  @State private var choice: ChosenScanDestination?

  private var current: Bool {
    phase == .active && sceneID == scope.scene && store.scanDestinationScopeIsCurrent(scope)
  }

  var body: some View {
    Group {
      if current {
        if let choice {
          PhotoBackupReviewView(
            destination: choice.target, choice: choice, runs: store.folderBackupRuns)
        } else {
          ScanDestinationPicker(scope: scope, mode: .cameraBackup) { selected in
            guard current, store.scanDestinationIsCurrent(selected.target, choice: selected) else {
              return
            }
            choice = selected
          }
        }
      }
    }
    .onChange(of: current, initial: true) { _, available in
      if !available { dismiss() }
    }
  }
}
