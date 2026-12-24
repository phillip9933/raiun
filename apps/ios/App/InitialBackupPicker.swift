import RaiunCore
import SwiftUI

extension InitialBackup {
  var title: LocalizedStringKey {
    switch self {
    case .allFiles: "All files"
    case .newFilesOnly: "New files only"
    case .skipIdentical: "Skip identical files"
    case .missingOnly: "Only upload missing files"
    }
  }

  var explanation: LocalizedStringKey {
    switch self {
    case .allFiles: "Review all eligible files. Existing cloud files are never overwritten."
    case .newFilesOnly:
      "Saving records which items are here now. Later additions are eligible even if they have an older date."
    case .skipIdentical:
      "Compare files at the same destination. Skip verified matches and ask about conflicts. Comparing may download files."
    case .missingOnly:
      "Skip every file already at the destination, even if the contents differ. Upload only confirmed missing files."
    }
  }
}

struct InitialBackupPicker: View {
  @Binding var selection: InitialBackup

  var body: some View {
    Section {
      Picker("Initial backup", selection: $selection) {
        ForEach(InitialBackup.allCases, id: \.self) { mode in
          Text(mode.title).tag(mode)
        }
      }
      .pickerStyle(.inline)
      .accessibilityIdentifier("backup.initial")
    } footer: {
      Text(selection.explanation).fixedSize(horizontal: false, vertical: true)
    }
  }
}

struct BackupConflictPrompt: ViewModifier {
  @ObservedObject var conflicts: BackupConflictDecision
  @Environment(\.scenePhase) private var phase

  func body(content: Content) -> some View {
    content
      .alert(
        "A file already exists",
        isPresented: Binding(get: { conflicts.request != nil }, set: { _ in }),
        presenting: conflicts.request
      ) { request in
        Button("Skip this file") { conflicts.resolve(request.id, skip: true) }
        Button("Cancel all conflicts", role: .cancel) { conflicts.resolve(request.id, skip: false) }
      } message: { request in
        Text(
          "“\(request.name)” is already in the destination. Cancel all stops the rest of this backup. Existing files stay in place."
        )
      }
      .onDisappear { conflicts.dismiss() }
      .onChange(of: phase) { _, next in
        if next != .active { conflicts.dismiss() }
      }
  }
}

struct InitialBackupEditor: View {
  let profile: FolderBackupProfile
  let save: @MainActor (InitialBackup) async throws -> Void
  @State private var selection: InitialBackup
  @State private var work: Task<Void, Never>?
  @State private var failed = false
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase

  init(
    profile: FolderBackupProfile, save: @escaping @MainActor (InitialBackup) async throws -> Void
  ) {
    self.profile = profile
    self.save = save
    _selection = State(initialValue: profile.initialBackup)
  }

  var body: some View {
    NavigationStack {
      Form {
        Text(verbatim: profile.name).font(.headline)
        InitialBackupPicker(selection: $selection).disabled(work != nil)
        if work != nil { ProgressView("Checking backup settings…") }
        if failed { Text("Raiun could not save the backup profile. Check the folder and account.") }
      }
      .navigationTitle("Initial backup")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") {
            work?.cancel()
            dismiss()
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save profile") {
            failed = false
            work = Task {
              defer { work = nil }
              do { try await save(selection) } catch {
                if !Task.isCancelled { failed = true }
              }
            }
          }.disabled(selection == profile.initialBackup || work != nil || phase != .active)
        }
      }
    }
    .onDisappear { work?.cancel() }
    .onChange(of: phase) { _, next in
      if next != .active { work?.cancel() }
    }
  }
}
