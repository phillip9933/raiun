import Foundation
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

private final class TextFilesCopyLease: Sendable {
  private let valid = Mutex(true)

  func revoke() { valid.withLock { $0 = false } }

  func requireCurrent() throws {
    try Task.checkCancellation()
    guard valid.withLock({ $0 }) else { throw CancellationError() }
  }
}

@MainActor
struct TextFilesCopySheet: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunTheme) private var theme
  let review: TextFilesCopyReview
  @Binding var activePicker: UUID?
  @State private var filename: String
  @State private var folder: URL?
  @State private var picker: PickerRequest?
  @State private var pickerDismissed = true
  @State private var task: Task<Void, Never>?
  @State private var lease: TextFilesCopyLease?
  @State private var notice: LocalizedStringKey?
  @State private var saved = false

  private struct PickerRequest: Identifiable { let id = UUID() }

  init(review: TextFilesCopyReview, activePicker: Binding<UUID?>) {
    self.review = review
    _activePicker = activePicker
    _filename = State(initialValue: review.originalName)
  }

  private var current: Bool {
    review.ownsScene(sceneID) && store.textFilesCopyIsCurrent(review)
  }

  private var pickerInProgress: Bool { activePicker == review.id }

  private var ready: Bool {
    current && scenePhase == .active && !pickerInProgress && !saved && task == nil
  }

  var body: some View {
    NavigationStack {
      Form {
        if current && scenePhase == .active {
          if !saved {
            TextField("Name", text: $filename)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .disabled(!ready)
              .accessibilityIdentifier("text-files-copy.name")
            Button("Choose folder", systemImage: "folder", action: chooseFolder)
              .disabled(!ready)
              .accessibilityIdentifier("text-files-copy.choose-folder")
            if let folder {
              LabeledContent("Folder") { Text(verbatim: folder.lastPathComponent) }
                .accessibilityIdentifier("text-files-copy.folder")
            }
            Button("Save a copy", action: save)
              .disabled(!ready || folder == nil || filename.isEmpty)
              .accessibilityIdentifier("text-files-copy.save")
          }
          if task != nil { ProgressView() }
          if let notice {
            Text(notice).fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("text-files-copy.result")
          }
        }
      }
      .scrollContentBackground(.hidden)
      .background(theme.canvas)
      .navigationTitle("Save a copy to Files")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(saved ? "Done" : "Cancel", action: close).disabled(task != nil)
        }
      }
    }
    .sheet(item: $picker, onDismiss: pickerDidDismiss) { request in
      RaiunDocumentPicker(
        contentTypes: [.folder], asCopy: false,
        accessibilityIdentifier: "text-files-copy.folder-picker",
        onSelected: { selected($0, request: request.id) },
        onCancel: { selected([], request: request.id) })
    }
    .interactiveDismissDisabled(pickerInProgress || task != nil)
    .onChange(of: current, initial: true) { _, available in
      if !available { close() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        finishPickerIfActive()
      } else if phase == .background || !pickerInProgress {
        close()
      }
    }
    .onDisappear { clear() }
  }

  private func chooseFolder() {
    guard ready, store.textFilesCopyReadRevision(review) != nil else { return }
    notice = nil
    folder = nil
    pickerDismissed = false
    activePicker = review.id
    picker = PickerRequest()
  }

  private func selected(_ urls: [URL], request: UUID) {
    guard picker?.id == request, pickerInProgress, current, scenePhase != .background else {
      return
    }
    if urls.count == 1, let chosen = urls.first, chosen.isFileURL {
      folder = chosen
    } else if !urls.isEmpty {
      notice = "Choose one folder."
    }
    picker = nil
  }

  private func pickerDidDismiss() {
    pickerDismissed = true
    finishPickerIfActive()
  }

  private func finishPickerIfActive() {
    guard pickerInProgress, pickerDismissed, scenePhase == .active else { return }
    guard current, store.textFilesCopyReadRevision(review) != nil else {
      close()
      return
    }
    activePicker = nil
  }

  private func save() {
    guard ready, let folder, let revision = store.textFilesCopyReadRevision(review) else {
      return
    }
    let name = filename
    let attempt = TextFilesCopyLease()
    lease = attempt
    notice = nil
    task = Task {
      defer {
        if lease === attempt {
          task = nil
          lease = nil
        }
      }
      do {
        _ = try await store.saveTextFilesCopy(
          review, basename: name, selection: [folder], revision: revision,
          requireCurrentAttempt: { try attempt.requireCurrent() })
        try attempt.requireCurrent()
        guard lease === attempt, current, scenePhase == .active else { return }
        notice = "Copy saved to Files."
        saved = true
      } catch {
        guard lease === attempt, current, scenePhase == .active, !Task.isCancelled else {
          return
        }
        notice = exportFailure(error)
      }
    }
  }

  private func exportFailure(_ error: Error) -> LocalizedStringKey {
    switch error as? OCNoteExportError {
    case .invalidName?: return "Use a valid filename with the original extension."
    case .destinationExists?:
      return "A file with this name already exists. Choose a different name."
    case .publishUncertain?, .cleanupFailed(publishMayHaveOccurred: true)?:
      folder = nil
      return "A copy may already exist. Check the selected folder before trying again."
    case .exclusivePublishUnavailable?:
      return "This folder does not support creating a copy safely."
    default: return "This file copy could not be saved."
    }
  }

  private func clear() {
    lease?.revoke()
    lease = nil
    task?.cancel()
    task = nil
    picker = nil
    if pickerInProgress { activePicker = nil }
    folder = nil
  }

  private func close() {
    clear()
    dismiss()
  }
}
