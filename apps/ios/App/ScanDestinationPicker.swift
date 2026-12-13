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

/// Each visit owns its read, even when navigating back to the same folder.
/// Invalidate before SwiftUI schedules the next task, never from onChange.
struct ScanPickerListing {
  private(set) var folderID: UUID?
  private(set) var revision = UUID()
  private(set) var rows: [ScanFolderCandidate] = []
  private(set) var loading = true
  private(set) var slow = false
  var failed = false

  mutating func reload(folderID: UUID?) {
    self = Self()
    self.folderID = folderID
  }

  func ready(for folderID: UUID?) -> Bool {
    self.folderID == folderID && !loading && !failed
  }

  mutating func allowRetry(for request: UUID) {
    guard revision == request, loading else { return }
    slow = true
  }

  mutating func finish(_ request: UUID, rows: [ScanFolderCandidate]?) {
    guard revision == request, loading else { return }
    self.rows = rows ?? []
    failed = rows == nil
    loading = false
    slow = false
  }
}

struct ScanDestinationPicker: View {
  enum Mode: Equatable {
    case scan
    case cameraBackup
    case folderBackup
    case sync

    var canCreateFolder: Bool { self == .folderBackup }
    var title: LocalizedStringKey {
      switch self {
      case .scan: "Choose scan destination"
      case .cameraBackup: "Choose backup destination"
      case .folderBackup: "Choose backup destination"
      case .sync: "Choose cloud folder"
      }
    }
    var confirmTitle: LocalizedStringKey {
      switch self {
      case .scan: "Use this folder"
      case .cameraBackup: "Back up in this folder"
      case .folderBackup, .sync: "Use this folder"
      }
    }
    var unavailable: LocalizedStringKey {
      switch self {
      case .scan: "Scan destination is unavailable."
      case .cameraBackup: "Camera backup destination is unavailable."
      case .folderBackup: "Backup destination is unavailable."
      case .sync: "Cloud folder is unavailable."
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
  @State private var listing = ScanPickerListing()
  @State private var failureMessage: LocalizedStringKey?
  @State private var confirming: Task<Void, Never>?
  @State private var creationTask: Task<Void, Never>?
  @State private var mutationAdmission: ScanPickerMutationAdmission?
  @State private var newFolderName = ""
  @State private var creating = false
  @State private var withdrawn = false

  private var location: ScanFolderCandidate? { trail.last }
  private var busy: Bool { confirming != nil || creating }
  private var locationLoaded: Bool { listing.ready(for: location?.id) }
  private var current: Bool {
    !withdrawn && phase == .active && sceneID == scope.scene
      && store.scanDestinationScopeIsCurrent(scope)
  }

  var body: some View {
    let folder = location
    let request = current ? listing.revision : nil
    Group {
      if embedded {
        navigationContent
      } else {
        NavigationStack { navigationContent }
      }
    }
    .privacySensitive()
    .task(id: request) {
      if let request { await load(folder, request: request) }
    }
    .onChange(of: current) { _, value in
      if !value {
        withdraw()
        dismiss()
      }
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
        .disabled(!current || location == nil || !locationLoaded || busy)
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
          guard current, !busy, self.location?.id == location.id else { return }
          trail.removeLast()
          reload()
        }
        .disabled(busy)
      }
      if mode.canCreateFolder, location != nil {
        createFolderControls
      }
      if listing.loading {
        let request = listing.revision
        ProgressView("Checking folders…")
          .task(id: request) {
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard current, !Task.isCancelled else { return }
            listing.allowRetry(for: request)
          }
      } else if listing.rows.isEmpty && !listing.failed {
        Text(location == nil ? "No ordinary Spaces are available." : "No folders are available.")
      } else {
        ForEach(listing.rows) { row in
          Button {
            guard current, !busy, listing.rows.contains(where: { $0.id == row.id }) else { return }
            trail.append(row)
            reload()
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
      if listing.failed {
        Text(failureMessage ?? "This destination could not be verified. Choose a different folder.")
      }
      if listing.failed || listing.slow {
        Button("Refresh") {
          guard current, !busy else { return }
          reload()
        }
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

  private func reload() {
    mutationAdmission?.withdraw()
    mutationAdmission = nil
    failureMessage = nil
    listing.reload(folderID: location?.id)
  }

  private func load(_ folder: ScanFolderCandidate?, request: UUID) async {
    guard current, !Task.isCancelled, listing.revision == request, listing.loading,
      location?.id == folder?.id, listing.folderID == folder?.id
    else { return }
    let result: [ScanFolderCandidate]?
    do {
      if let folder {
        result = try await store.scanDestinationFolders(in: folder, scope: scope)
      } else {
        result = try store.scanDestinationRoots(scope)
      }
    } catch {
      result = nil
    }
    guard !Task.isCancelled, current, location?.id == folder?.id else { return }
    listing.finish(request, rows: result)
  }

  private func createFolder() {
    guard current, let parent = location, mode.canCreateFolder, !busy else { return }
    let name = newFolderName
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    guard locationLoaded else { return }
    creating = true
    listing.failed = false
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
          !Task.isCancelled
        else { throw CancellationError() }
        let admission = ScanPickerMutationAdmission(
          store: store, scope: scope, parentID: parent.id)
        mutationAdmission = admission
        let requireCurrent: @Sendable () async throws -> Void = {
          try await MainActor.run { try admission.requireCurrent(for: parent.id) }
        }
        try await requireCurrent()
        guard current, location?.id == parent.id,
          locationLoaded, !Task.isCancelled
        else { throw CancellationError() }
        _ = try await store.createBackupPickerFolder(
          name: name, in: parent, scope: scope, requireCurrent: requireCurrent)
        try Task.checkCancellation()
        try await requireCurrent()
        guard current, location?.id == parent.id else { return }
        newFolderName = ""
        reload()
      } catch {
        guard current, !Task.isCancelled else { return }
        listing.failed = true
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
    listing.reload(folderID: nil)
    mutationAdmission?.withdraw()
    mutationAdmission = nil
    confirming?.cancel()
    creationTask?.cancel()
  }

  private func confirm() {
    guard current, locationLoaded, let folder = location, !busy else { return }
    confirming = Task { @MainActor in
      defer { confirming = nil }
      do {
        let choice = try await store.chooseScanDestination(folder, scope: scope)
        guard !Task.isCancelled, current, location?.id == folder.id, locationLoaded else { return }
        onChoose(choice)
        if mode != .cameraBackup || embedded { dismiss() }
      } catch {
        if !Task.isCancelled, current { listing.failed = true }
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
