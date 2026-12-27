import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct NativeArchiveSaveView: View {
  let candidate: ArchiveMemberSaveCandidate
  let access: NativePreviewAccess
  @Binding var pickerActive: Bool
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var folder: URL?
  @State private var picker: PickerRequest?
  @State private var pickerDismissed = true
  @State private var work: Task<Void, Never>?
  @State private var notice: LocalizedStringKey?
  @State private var saved = false

  private struct PickerRequest: Identifiable { let id = UUID() }

  private var current: Bool { sceneID == access.scene && access.isCurrent(in: store) }

  private var ready: Bool {
    current && phase == .active && access.activeRevision(in: store) != nil
      && !pickerActive && work == nil && !saved
  }

  var body: some View {
    NavigationStack {
      Form {
        if current && phase == .active {
          LabeledContent("Archive entry") { Text(verbatim: candidate.member.path) }
          LabeledContent("Name") { Text(verbatim: candidate.name) }
          Text(
            "Raiun reads this archive again to verify the selected file. The copy will be outside Raiun and may sync with the Files provider you choose."
          )
          if !saved {
            Button("Choose folder", systemImage: "folder", action: chooseFolder)
              .disabled(!ready)
            if let folder {
              LabeledContent("Folder") { Text(verbatim: folder.lastPathComponent) }
            }
            Button("Save a copy", action: save)
              .disabled(!ready || folder == nil)
          }
          if work != nil {
            ProgressView("Saving copy…")
            Button("Cancel") { work?.cancel() }
          }
          if let notice {
            Text(notice).accessibilityIdentifier("archive-save.result")
          }
        }
      }
      .navigationTitle("Save a copy to Files")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(saved ? "Done" : "Cancel") { dismiss() }
            .disabled(work != nil)
        }
      }
    }
    .privacySensitive()
    .sheet(item: $picker, onDismiss: pickerDidDismiss) { request in
      RaiunDocumentPicker(
        contentTypes: [.folder], asCopy: false,
        accessibilityIdentifier: "archive-save.folder-picker",
        onSelected: { selected($0, request: request.id) },
        onCancel: { selected([], request: request.id) })
    }
    .interactiveDismissDisabled(pickerActive || work != nil)
    .onChange(of: current, initial: true) { _, current in
      if !current { dismiss() }
    }
    .onChange(of: phase) { _, phase in
      if phase == .active {
        finishPickerIfActive()
      } else if phase == .background || !pickerActive {
        dismiss()
      }
    }
    .onReceive(store.appLock.objectWillChange) { _ in finishPickerIfActive() }
    .onDisappear {
      work?.cancel()
      work = nil
      picker = nil
      pickerActive = false
      folder = nil
    }
  }

  private func chooseFolder() {
    guard ready else { return }
    pickerActive = true
    pickerDismissed = false
    folder = nil
    notice = nil
    picker = PickerRequest()
  }

  private func selected(_ urls: [URL], request: UUID) {
    guard picker?.id == request, pickerActive, current, phase != .background else { return }
    if urls.count == 1, let chosen = urls.first, chosen.isFileURL {
      folder = chosen
    } else if !urls.isEmpty {
      notice = "Choose one folder."
    }
    picker = nil
  }

  private func pickerDidDismiss() {
    picker = nil
    pickerDismissed = true
    finishPickerIfActive()
  }

  private func finishPickerIfActive() {
    if pickerActive, pickerDismissed, phase == .active,
      current, access.activeRevision(in: store) != nil
    {
      pickerActive = false
    }
  }

  private func save() {
    guard ready, let folder, let revision = access.activeRevision(in: store) else { return }
    notice = nil
    work = Task {
      defer { work = nil }
      do {
        try await store.saveArchiveMember(candidate, from: access, revision: revision, to: folder)
        guard current, phase == .active else { return }
        notice = "Copy saved to Files."
        saved = true
      } catch {
        guard current, phase == .active else { return }
        notice = message(for: error)
      }
    }
  }

  private func message(for error: any Error) -> LocalizedStringKey {
    if error is CancellationError { return "Save cancelled." }
    switch error as? OCNoteExportError {
    case .destinationExists?:
      return "A file with this name already exists. Choose a different folder."
    case .publishUncertain?, .cleanupFailed?:
      folder = nil
      return "A copy may already exist. Check the selected folder before trying again."
    case .exclusivePublishUnavailable?:
      return "This folder does not support creating a copy safely."
    default:
      return "The archive file could not be saved. Check the destination or refresh the archive."
    }
  }
}
