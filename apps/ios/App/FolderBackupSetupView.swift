import RaiunCore
import SwiftUI
import UniformTypeIdentifiers

struct FolderBackupSetupView: View {
  private enum Entry {
    case files(OrdinaryFolderDestination)
    case settings(ScanDestinationScope)
  }

  @Environment(\.raiunTheme) private var theme
  private let entry: Entry
  private let onSaved: @MainActor () -> Void
  private var onSyncSaved: (@MainActor (UUID) -> Void)?
  private var isSync: Bool { onSyncSaved != nil }
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var source: FolderBackupSource?
  @State private var sourceName = ""
  @State private var exclusionDraft = FolderBackupExclusionDraft()
  @State private var mediaType = FolderBackupMediaType.allFiles
  @State private var dateOrganization = "NONE"
  @State private var startPaused = false
  @State private var initialBackup: InitialBackup = .allFiles
  @State private var unmeteredOnly = true
  @State private var selecting = false
  @State private var destinationScope: ScanDestinationScope?
  @State private var chosenDestination: ChosenScanDestination?
  @State private var needsNewDestination = false
  @State private var work: Task<Void, Never>?
  @State private var failure: String?
  @State private var exited = false

  init(destination: OrdinaryFolderDestination) {
    entry = .files(destination)
    onSaved = {}
  }

  init(settingsScope: ScanDestinationScope, onSaved: @escaping @MainActor () -> Void) {
    entry = .settings(settingsScope)
    self.onSaved = onSaved
  }

  init(syncScope: ScanDestinationScope, onSyncSaved: @escaping @MainActor (UUID) -> Void) {
    entry = .settings(syncScope)
    onSaved = {}
    self.onSyncSaved = onSyncSaved
  }

  private var current: Bool {
    guard !exited else { return false }
    switch entry {
    case .files(let origin):
      return store.folderDestinationIsCurrent(origin)
    case .settings(let scope):
      return sceneID == scope.scene && store.folderBackupFormIsCurrent(scope)
    }
  }

  private var destinationCurrent: Bool {
    guard !needsNewDestination else { return false }
    guard let chosenDestination else {
      if case .files = entry { return true }
      return false
    }
    return store.scanDestinationIsCurrent(chosenDestination.target, choice: chosenDestination)
  }
  private var canChooseDestination: Bool { current && scenePhase == .active && work == nil }
  private var ready: Bool { canChooseDestination && destinationCurrent }
  private var dateOrganizationValid: Bool {
    FolderBackupDateOrganizationPicker.isValid(
      dateOrganization, timeZoneIdentifier: TimeZone.current.identifier)
  }
  private var selectedDestination: OrdinaryFolderDestination? {
    guard !needsNewDestination else { return nil }
    if let chosenDestination { return chosenDestination.target }
    if case .files(let origin) = entry { return origin }
    return nil
  }

  var body: some View {
    NavigationStack {
      Form {
        if current {
          if isSync {
            Section {
              Text("Choose two folders. Saving the pair won’t copy any files.")
            }
          }
          Section(isSync ? "Device folder" : "Source folder") {
            if source != nil {
              Text(verbatim: sourceName).fixedSize(horizontal: false, vertical: true)
            }
            Button("Choose folder in Files") { selecting = true }.disabled(!canChooseDestination)
            Text(
              isSync
                ? "Raiun keeps access to this folder. Automatic transfers are off until you turn them on."
                : "Raiun keeps access to the selected folder for this backup profile."
            )
            .font(.caption).foregroundStyle(theme.mutedText)
          }
          Section(isSync ? "Cloud folder" : "Destination") {
            if let selectedDestination {
              Text(verbatim: selectedDestination.session.account.displayName)
              Text(verbatim: selectedDestination.session.account.server.host ?? "")
                .font(.caption).foregroundStyle(theme.mutedText)
              Text(
                verbatim: selectedDestination.space.destinationLabel(
                  for: selectedDestination.folder)
              )
              .font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            }
            Button(selectedDestination == nil ? "Choose folder" : "Change folder") {
              beginDestinationSelection()
            }
            .disabled(!canChooseDestination || sceneID == nil)
            .accessibilityIdentifier("backup.destination.change")
          }
          if !isSync {
            Section {
              FolderBackupMediaTypePicker(selection: $mediaType)
            }
            .disabled(!ready)
            InitialBackupPicker(selection: $initialBackup).disabled(!ready)
            Section {
              Toggle("Start paused", isOn: $startPaused)
                .accessibilityIdentifier("backup.startPaused")
            }
            .disabled(!ready)
            Section("Organization") {
              FolderBackupDateOrganizationPicker(selection: $dateOrganization)
            }
            .disabled(!ready)
            Section("Exclusions") {
              FolderBackupExclusionFields(draft: $exclusionDraft, canEdit: { ready })
            }
            .disabled(!ready)
            Section {
              Toggle("Unmetered network only", isOn: $unmeteredOnly)
                .accessibilityIdentifier("backup.setup.unmetered")
            } footer: {
              Text("Require an unmetered connection to the server while this backup runs.")
                .font(.caption).foregroundStyle(theme.mutedText)
            }
            .disabled(!ready)
          }
          if work != nil {
            ProgressView(isSync ? "Checking folders…" : "Checking backup settings…")
          }
          if let failure {
            Text(verbatim: failure).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .navigationTitle(isSync ? "Add sync" : "Set up folder backup")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close) }
        ToolbarItem(placement: .confirmationAction) {
          Button(isSync ? "Save & review" : "Save profile", action: save)
            .disabled(
              !ready || source == nil
                || (!isSync && (!dateOrganizationValid || !exclusionDraft.isValid)))
        }
      }
      .navigationDestination(isPresented: showsDestinationPicker) {
        if let scope = destinationScope {
          ScanDestinationPicker(scope: scope, mode: isSync ? .sync : .folderBackup, embedded: true)
          { selected in
            guard current, sceneID == scope.scene,
              store.scanDestinationScopeIsCurrent(scope),
              selected.scope.id == scope.id,
              store.scanDestinationIsCurrent(selected.target, choice: selected)
            else { return }
            chosenDestination = selected
            needsNewDestination = false
            failure = nil
          }
        }
      }
    }
    .fileImporter(isPresented: $selecting, allowedContentTypes: [.folder], onCompletion: picked)
    .onChange(of: scenePhase == .active && !current) { _, invalid in
      if invalid, !exited, let sceneID, store.appLock.sceneIsActive(sceneID),
        UIApplication.shared.applicationState == .active
      {
        close()
      }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background { close() }
      if phase == .inactive {
        work?.cancel()
        destinationScope = nil
        if chosenDestination != nil {
          chosenDestination = nil
          needsNewDestination = true
          failure = String(localized: "Choose the destination again before saving.")
        }
      }
    }
    .onDisappear { work?.cancel() }
  }

  private var showsDestinationPicker: Binding<Bool> {
    Binding(
      get: { destinationScope != nil },
      set: { if !$0 { destinationScope = nil } })
  }

  private func beginDestinationSelection() {
    guard canChooseDestination, let sceneID else { return }
    do {
      switch entry {
      case .files(let origin):
        destinationScope = try store.scanDestinationScope(origin: origin, scene: sceneID)
      case .settings(let scope):
        destinationScope = try store.folderBackupDestinationScope(
          session: scope.session, scene: sceneID)
      }
    } catch {
      failure = Self.message(error)
    }
  }

  private func picked(_ result: Result<URL, any Error>) {
    guard current, work == nil else { return }
    // The source grant belongs to the account. Choosing a destination is
    // independent and still requires a fresh scope before the profile is saved.
    let saved: SavedAccount
    switch entry {
    case .files(let folder): saved = folder.session.account
    case .settings(let scope): saved = scope.session.account
    }
    let url: URL
    do { url = try result.get() } catch {
      failure = "The source folder could not be selected. Try opening Files again."
      return
    }
    let account = CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName)
    failure = nil
    work = Task {
      defer { work = nil }
      let capture = Task.detached(priority: .utility) {
        try FolderBackupSource.capture(url, account: account)
      }
      do {
        let bookmark = try await withTaskCancellationHandler {
          try await capture.value
        } onCancel: {
          capture.cancel()
        }
        try Task.checkCancellation()
        guard current else { return }
        source = bookmark
        sourceName = url.lastPathComponent
      } catch {
        if current && !Task.isCancelled { failure = Self.message(error) }
      }
    }
  }

  private func save() {
    guard ready, isSync || (dateOrganizationValid && exclusionDraft.isValid), let source else {
      return
    }
    let exclusions = exclusionDraft.exclusions
    failure = nil
    work = Task {
      defer { work = nil }
      do {
        let zone = TimeZone.current.identifier
        switch entry {
        case .files(let origin):
          try await store.saveFolderBackup(
            source, name: sourceName, exclusions: exclusions, dateOrganization: dateOrganization,
            timeZoneIdentifier: zone, destination: origin,
            mediaType: mediaType, initialBackup: initialBackup, startPaused: startPaused,
            unmeteredOnly: unmeteredOnly, choice: chosenDestination)
        case .settings(let scope):
          guard let chosenDestination, chosenDestination.scope.scene == scope.scene,
            chosenDestination.scope.session.id == scope.session.id
          else { return }
          if let onSyncSaved {
            let id = try await store.saveSyncPair(
              source: source, name: sourceName, choice: chosenDestination)
            guard current, destinationCurrent else { return }
            onSyncSaved(id)
            close()
            return
          }
          try await store.saveFolderBackup(
            source, name: sourceName, exclusions: exclusions, dateOrganization: dateOrganization,
            timeZoneIdentifier: zone, settingsScope: chosenDestination.scope,
            choice: chosenDestination,
            mediaType: mediaType, initialBackup: initialBackup, startPaused: startPaused,
            unmeteredOnly: unmeteredOnly)
        }
        try Task.checkCancellation()
        if current && destinationCurrent {
          store.library.message = "Backup profile saved."
          onSaved()
          close()
        }
      } catch {
        guard current, !Task.isCancelled else { return }
        if isSync, error as? FolderSyncPreview.Failure != .overlap {
          failure = String(
            localized: "Couldn’t save this sync pair. Check both folders and try again.")
        } else {
          failure = Self.message(error)
        }
      }
    }
  }

  private func invalidate() {
    exited = true
    work?.cancel()
    source = nil
    sourceName = ""
    exclusionDraft = FolderBackupExclusionDraft()
    mediaType = .allFiles
    chosenDestination = nil
    destinationScope = nil
  }

  private func close() {
    invalidate()
    dismiss()
  }

  private static func message(_ error: Error) -> String {
    if error as? FolderSyncPreview.Failure == .overlap {
      return String(
        localized: "Choose folders that don’t overlap another sync pair or active backup.")
    }
    if let error = error as? FolderBackupSourceError { return error.localizedDescription }
    if let error = error as? FolderBackupProfileError { return error.localizedDescription }
    if error as? BackupPlanningError == .invalidRules { return "Check the exclusion patterns." }
    if let error = error as? CloudError { return error.localizedDescription }
    if let error = error as? VerifiedFolderCreationError { return error.localizedDescription }
    return "Raiun could not save the backup profile. Check the folder and account."
  }
}
