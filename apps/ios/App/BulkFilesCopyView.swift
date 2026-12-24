import RaiunCore
import SwiftUI
import UniformTypeIdentifiers

struct BulkFilesCopyView: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  let review: BulkFilesCopyReview

  @State private var picker: PickerRequest?
  @State private var pickerOpen = false
  @State private var pickerDismissed = false
  @State private var selectedFolder: URL?
  @State private var destination: OCNoteExport.OrdinaryDestination?
  @State private var checking: Task<Void, Never>?
  @State private var saving: Task<Void, Never>?
  @State private var lease: BulkFilesCopyLease?
  @State private var outcomes: [BulkFilesCopyOutcome]?
  @State private var stopping = false
  @State private var startFailed = false
  @State private var pickerFailed = false

  private struct PickerRequest: Identifiable { let id = UUID() }

  private var current: Bool {
    sceneID == review.scene && review.contextIsCurrent(in: store)
  }

  private var ready: Bool {
    current && scenePhase == .active && review.unsupported.isEmpty && !pickerOpen
      && checking == nil && saving == nil && outcomes == nil
  }

  var body: some View {
    NavigationStack {
      Form {
        if current && scenePhase == .active {
          Section("Source") {
            LabeledContent("Account", value: review.account.displayName)
            LabeledContent(
              "Server", value: review.account.server.host ?? review.account.server.absoluteString)
            LabeledContent("Folder", value: review.sourcePath)
          }
          Section {
            ForEach(Array(review.targets.enumerated()), id: \.element.id) { index, target in
              VStack(alignment: .leading) {
                Label(target.item.name, systemImage: "doc")
                if review.unsupported.contains(target.id) {
                  Text("Unavailable for this copy").font(.caption).foregroundStyle(.secondary)
                } else if let outcomes {
                  Text(outcomes[index].label).font(.caption).foregroundStyle(.secondary)
                } else if let size = target.item.size {
                  Text(size, format: .byteCount(style: .file)).font(.caption).foregroundStyle(
                    .secondary)
                }
              }
              .accessibilityElement(children: .combine)
            }
          } header: {
            Text("\(review.targets.count) selected")
          } footer: {
            if !review.unsupported.isEmpty {
              Text("Choose files up to 16 MiB with names that Files accepts.")
            }
          }
          Section {
            if let destination {
              LabeledContent("Folder", value: destination.folder.lastPathComponent)
                .accessibilityIdentifier("files.selection.copy-folder")
            }
            if outcomes == nil {
              Button("Choose folder", systemImage: "folder", action: choose)
                .disabled(!ready)
            }
            if checking != nil { ProgressView("Checking selected folder…") }
            if pickerFailed {
              Text("Couldn’t open the selection in Files. Check access and try again.")
            }
          } header: {
            Text("Destination")
          } footer: {
            Text("Copies in Files are outside Raiun’s App Lock.")
            Text("Existing names are skipped.")
          }
          if let outcomes {
            Section {
              if saving != nil {
                if stopping { ProgressView("Stopping…") } else { ProgressView("Saving copies…") }
              }
              Text("\(outcomes.count(where: { $0 == .saved })) of \(outcomes.count) saved")
              if startFailed {
                Text("Could not start saving copies.")
              }
              if saving == nil && outcomes.contains(where: { $0 != .saved }) {
                Text("Check the chosen folder before trying again.").foregroundStyle(.secondary)
              }
            }
            .accessibilityIdentifier("files.selection.copy-outcomes")
          }
        }
      }
      .navigationTitle("Save copies to Files")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          if let saving {
            Button("Stop", role: .cancel) {
              stopping = true
              lease?.revoke()
              saving.cancel()
            }
            .disabled(stopping)
          } else {
            Button(outcomes == nil ? "Cancel" : "Done", role: .cancel, action: close)
          }
        }
        if outcomes == nil {
          ToolbarItem(placement: .confirmationAction) {
            Button("Save copies", action: save)
              .disabled(!ready || destination == nil)
              .accessibilityIdentifier("files.selection.copy-confirm")
          }
        }
      }
    }
    .sheet(item: $picker, onDismiss: pickerDidDismiss) { request in
      RaiunDocumentPicker(
        contentTypes: [.folder], asCopy: false,
        accessibilityIdentifier: "files.selection.copy-folder-picker",
        onSelected: { selected($0, request: request.id) },
        onCancel: { selected([], request: request.id) })
    }
    .interactiveDismissDisabled(pickerOpen || saving != nil)
    .onChange(of: current, initial: true) { _, available in
      if !available { close() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        finishPickerIfActive()
      } else if phase == .background || !pickerOpen {
        close()
      }
    }
    .onDisappear { clear() }
  }

  private func choose() {
    guard ready, review.activeRevision(in: store) != nil else { return }
    destination = nil
    selectedFolder = nil
    pickerFailed = false
    pickerDismissed = false
    pickerOpen = true
    picker = PickerRequest()
  }

  private func selected(_ urls: [URL], request: UUID) {
    guard picker?.id == request, pickerOpen, current, scenePhase != .background
    else { return }
    if urls.count == 1, let folder = urls.first, folder.isFileURL {
      selectedFolder = folder
    } else if !urls.isEmpty {
      pickerFailed = true
    }
    picker = nil
  }

  private func pickerDidDismiss() {
    pickerDismissed = true
    finishPickerIfActive()
  }

  private func finishPickerIfActive() {
    guard pickerOpen, pickerDismissed, scenePhase == .active else { return }
    guard current, let revision = review.activeRevision(in: store) else {
      close()
      return
    }
    pickerOpen = false
    guard let folder = selectedFolder else { return }
    selectedFolder = nil
    checking = Task {
      defer { checking = nil }
      do {
        let grant = try await store.captureBulkFilesCopyDestination(
          folder, review: review, revision: revision)
        try Task.checkCancellation()
        guard current else { return }
        destination = grant
      } catch {
        if !Task.isCancelled && current { pickerFailed = true }
      }
    }
  }

  private func save() {
    guard ready, let destination, let revision = review.activeRevision(in: store) else { return }
    let attempt = BulkFilesCopyLease()
    lease = attempt
    outcomes = Array(repeating: .notStarted, count: review.targets.count)
    saving = Task {
      defer {
        if lease === attempt {
          saving = nil
          lease = nil
        }
      }
      do {
        try await store.saveBulkFilesCopies(
          review, to: destination, revision: revision, lease: attempt
        ) {
          if lease === attempt && current { outcomes?[$0] = $1 }
        }
      } catch {
        if !Task.isCancelled && current { startFailed = true }
      }
    }
  }

  private func clear() {
    lease?.revoke()
    saving?.cancel()
    checking?.cancel()
    pickerOpen = false
    picker = nil
    selectedFolder = nil
    destination = nil
    lease = nil
    saving = nil
    checking = nil
  }

  private func close() {
    clear()
    dismiss()
  }
}

extension BulkFilesCopyOutcome {
  fileprivate var label: LocalizedStringKey {
    switch self {
    case .saved: "Saved"
    case .occupied: "Name already in use"
    case .failed: "Could not complete"
    case .uncertain: "Check Files"
    case .notStarted: "Not started"
    }
  }
}
