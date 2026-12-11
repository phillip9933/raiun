import RaiunCore
import SwiftUI
import UniformTypeIdentifiers

struct FolderBackupSetupView: View {
  @Environment(\.raiunTheme) private var theme
  let destination: OrdinaryFolderDestination
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var source: FolderBackupSource?
  @State private var sourceName = ""
  @State private var exclusionDraft = FolderBackupExclusionDraft()
  @State private var mediaType = FolderBackupMediaType.allFiles
  @State private var dateOrganization = "NONE"
  @State private var unmeteredOnly = true
  @State private var selecting = false
  @State private var destinationScope: ScanDestinationScope?
  @State private var chosenDestination: ChosenScanDestination?
  @State private var work: Task<Void, Never>?
  @State private var failure: String?
  @State private var exited = false

  private var current: Bool {
    !exited && store.folderDestinationIsCurrent(destination)
  }
  private var destinationCurrent: Bool {
    guard let chosenDestination else { return true }
    return store.scanDestinationIsCurrent(chosenDestination.target, choice: chosenDestination)
  }
  private var canChooseDestination: Bool { current && scenePhase == .active && work == nil }
  private var ready: Bool { canChooseDestination && destinationCurrent }
  private var dateOrganizationValid: Bool {
    FolderBackupDateOrganizationPicker.isValid(
      dateOrganization, timeZoneIdentifier: TimeZone.current.identifier)
  }
  private var selectedDestination: OrdinaryFolderDestination {
    chosenDestination?.target ?? destination
  }

  var body: some View {
    NavigationStack {
      Form {
        if current {
          Section("Destination") {
            Text(verbatim: selectedDestination.session.account.displayName)
            Text(verbatim: selectedDestination.session.account.server.host ?? "")
              .font(.caption).foregroundStyle(theme.mutedText)
            Text(verbatim: selectedDestination.space.name)
            Text(verbatim: selectedDestination.folderName).font(.headline)
            Button("Change folder") { beginDestinationSelection() }
              .disabled(!canChooseDestination || sceneID == nil)
              .accessibilityIdentifier("backup.destination.change")
          }
          Section("Source folder") {
            if source != nil {
              Text(verbatim: sourceName).fixedSize(horizontal: false, vertical: true)
            }
            Button("Choose folder in Files") { selecting = true }.disabled(!ready)
            Text("Raiun keeps access to the selected folder for this backup profile.")
              .font(.caption).foregroundStyle(theme.mutedText)
          }
          Section {
            FolderBackupMediaTypePicker(selection: $mediaType)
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
          if work != nil { ProgressView("Checking backup settings…") }
          if let failure {
            Text(verbatim: failure).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .navigationTitle("Set up folder backup")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close) }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save profile", action: save)
            .disabled(!ready || source == nil || !dateOrganizationValid || !exclusionDraft.isValid)
        }
      }
      .navigationDestination(isPresented: showsDestinationPicker) {
        if let scope = destinationScope {
          ScanDestinationPicker(scope: scope, mode: .folderBackup, embedded: true) { selected in
            guard current, sceneID == scope.scene,
              store.scanDestinationScopeIsCurrent(scope),
              selected.scope.id == scope.id,
              store.scanDestinationIsCurrent(selected.target, choice: selected)
            else { return }
            chosenDestination = selected
            failure = nil
          }
        }
      }
    }
    .fileImporter(isPresented: $selecting, allowedContentTypes: [.folder], onCompletion: picked)
    .onChange(of: current) { _, valid in if !valid && !exited { close() } }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background { close() }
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
      destinationScope = try store.scanDestinationScope(origin: destination, scene: sceneID)
    } catch {
      failure = Self.message(error)
    }
  }

  private func picked(_ result: Result<URL, any Error>) {
    guard current, work == nil else { return }
    let url: URL
    do { url = try result.get() } catch {
      failure = "The source folder could not be selected. Try opening Files again."
      return
    }
    let saved = destination.session.account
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
    guard ready, dateOrganizationValid, exclusionDraft.isValid, let source else { return }
    let exclusions = exclusionDraft.exclusions
    failure = nil
    work = Task {
      defer { work = nil }
      do {
        try await store.saveFolderBackup(
          source, name: sourceName, exclusions: exclusions, dateOrganization: dateOrganization,
          timeZoneIdentifier: TimeZone.current.identifier, destination: destination,
          mediaType: mediaType, unmeteredOnly: unmeteredOnly, choice: chosenDestination)
        try Task.checkCancellation()
        if current && destinationCurrent {
          store.library.message = "Backup profile saved."
          close()
        }
      } catch {
        if current && !Task.isCancelled { failure = Self.message(error) }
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
    if let error = error as? FolderBackupSourceError { return error.localizedDescription }
    if let error = error as? FolderBackupProfileError { return error.localizedDescription }
    if error as? BackupPlanningError == .invalidRules { return "Check the exclusion patterns." }
    if let error = error as? CloudError { return error.localizedDescription }
    if let error = error as? VerifiedFolderCreationError { return error.localizedDescription }
    return "Raiun could not save the backup profile. Check the folder and account."
  }
}
