import RaiunCore
import SwiftUI

struct FolderSyncLabels: View {
  let pair: FolderSyncPair
  @Environment(\.raiunTheme) private var theme

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label("Device folder", systemImage: "iphone").font(.caption).foregroundStyle(theme.mutedText)
      Text(verbatim: pair.name).font(.headline)
      Label("Cloud folder", systemImage: "cloud").font(.caption).foregroundStyle(theme.mutedText)
      Text(verbatim: cloudName).font(.body)
      if let date = pair.lastVerifiedCopy {
        Text("Last verified copy: \(date.formatted())")
          .font(.caption).foregroundStyle(theme.mutedText)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private var cloudName: String {
    let depth = pair.space.davRoot.pathComponents.count
    let names = pair.folder.pathComponents.dropFirst(depth)
    return ([pair.space.name] + names).joined(separator: " / ")
  }
}

struct FolderSyncReviewView: View {
  let pair: FolderSyncPair
  let session: AccountSearchContext
  @ObservedObject var runs: FolderBackupRunCoordinator
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @Environment(\.raiunSceneID) private var scene
  @Environment(\.raiunTheme) private var theme
  @State private var review: FolderSyncReviewSession?
  @State private var pending: FolderSyncPreview.Row?
  @State private var removeRevision: UUID?
  @State private var task: Task<Void, Never>?
  @State private var status: LocalizedStringKey?
  @State private var comparing = false
  @State private var visible = true

  private var current: Bool {
    visible && phase == .active && scene != nil && store.searchContextIsCurrent(session)
  }
  private var ready: Bool { current && task == nil && !runs.running }

  var body: some View {
    NavigationStack {
      List {
        if current {
          Section {
            FolderSyncLabels(pair: pair).raiunSettingsRowSurface()
            Button("Compare files", systemImage: "arrow.left.arrow.right", action: compare)
              .accessibilityIdentifier("sync.compare")
              .disabled(!ready)
              .raiunSettingsRowSurface()
            if task != nil {
              HStack {
                ProgressView()
                Text(comparing ? "Comparing files…" : "Copying file…")
                Spacer()
                Button("Stop") { task?.cancel() }
              }
              .raiunSettingsRowSurface()
            }
            if let status {
              Text(status).fixedSize(horizontal: false, vertical: true).raiunSettingsRowSurface()
            }
          } footer: {
            Text(
              "Only files directly in these folders, up to 16 MB each. Hidden files, subfolders and encrypted items are skipped. Changes and deletions stay for manual review."
            )
          }

          if let review {
            results(review.preview)
          }

          Section {
            Button("Remove sync pair", role: .destructive, action: requestRemoval)
              .disabled(!ready).raiunSettingsRowSurface()
          }
        }
      }
      .scrollContentBackground(.hidden)
      .background { RaiunSettingsBackground() }
      .navigationTitle("Two-way sync")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Back") {
            stop()
            dismiss()
          }
        }
      }
    }
    .privacySensitive()
    .interactiveDismissDisabled(task != nil)
    .task(id: review?.preview.id) {
      guard let preview = review?.preview else { return }
      do { try await Task.sleep(until: preview.expires, clock: .continuous) } catch { return }
      guard current, review?.preview.id == preview.id else { return }
      pending = nil
      review = nil
      status = "This comparison expired. Compare files again."
    }
    .onChange(of: current) { _, active in
      if !active { stop() }
    }
    .onAppear { visible = true }
    .onDisappear {
      visible = false
      stop()
    }
    .confirmationDialog(
      "Copy this file?",
      isPresented: Binding(
        get: { pending != nil }, set: { if !$0 { pending = nil } }),
      titleVisibility: .visible, presenting: pending
    ) { row in
      Button(copyLabel(row)) { apply(row) }
      Button("Cancel", role: .cancel) {}
    } message: { row in
      if case .suggestUpload = row.value {
        Text(
          "Upload \(row.name) to \(pair.space.name)? Avoid simultaneous changes. Some servers may replace a file created at the same time."
        )
      } else if case .offerDeviceRestore = row.value {
        Text("Restore the missing file \(row.name) in \(pair.name) from the verified cloud copy?")
      } else {
        Text("Download \(row.name) to \(pair.name)?")
      }
    }
    .alert(
      "Remove sync pair?",
      isPresented: Binding(
        get: { removeRevision != nil }, set: { if !$0 { removeRevision = nil } }),
      presenting: removeRevision
    ) { revision in
      Button("Remove", role: .destructive) { remove(revision) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text(
        "Raiun will forget this pair and its sync history. Files in both folders will stay where they are."
      )
    }
  }

  @ViewBuilder private func results(_ preview: FolderSyncPreview) -> some View {
    Section("Review changes") {
      if preview.rows.isEmpty {
        Text("Both folders are empty.").raiunSettingsRowSurface()
      }
      ForEach(preview.rows, id: \.name.utf8Identity) { row in
        VStack(alignment: .leading, spacing: 6) {
          Text(verbatim: row.name).fixedSize(horizontal: false, vertical: true)
          if FolderSyncPreview.copy(for: row) != nil {
            Button(copyLabel(row)) { pending = row }
              .buttonStyle(.borderless).disabled(!ready)
          } else {
            Text(explanation(row.value)).font(.footnote).foregroundStyle(theme.mutedText)
          }
        }
        .raiunSettingsRowSurface()
      }
    }
  }

  private func copyLabel(_ row: FolderSyncPreview.Row) -> LocalizedStringKey {
    if case .suggestUpload = row.value { return "Upload to cloud" }
    if case .offerDeviceRestore = row.value { return "Restore to device" }
    return "Download to device"
  }

  private func explanation(_ decision: FolderSyncDecision) -> LocalizedStringKey {
    switch decision {
    case .unchanged: "Up to date"
    case .conflict(.previousCopyMissing): "A previous copy is missing. Check both folders."
    case .conflict(.interruptedDownload): "Check the interrupted download."
    case .conflict(.occupied): "Skipped folder, protected item or ambiguous name."
    case .awaitingVerification: "Skipped. This item couldn’t be verified."
    default: "Review both copies. Neither will be replaced."
    }
  }

  private func stop() {
    task?.cancel()
    pending = nil
    removeRevision = nil
    review = nil
    status = nil
  }

  private func compare() {
    guard ready, let scene else { return }
    status = nil
    review = nil
    comparing = true
    task = Task {
      defer {
        task = nil
        comparing = false
      }
      do {
        let comparison = try await store.compareFolderSync(pair.id, session: session, scene: scene)
        try Task.checkCancellation()
        guard current else { return }
        review = comparison
      } catch {
        if current {
          status =
            error as? FolderSyncPreview.Failure == .overlap
            ? "Choose folders that don’t overlap another sync pair or active backup."
            : "Comparison stopped. Check both folders and try again."
        }
      }
    }
  }

  private func apply(_ row: FolderSyncPreview.Row) {
    guard ready, let review, review.scene == scene, review.context.id == session.id,
      pair.id == review.pair.id
    else { return }
    self.review = nil
    status = nil
    task = Task {
      defer { task = nil }
      do {
        try await store.applyFolderSync(row, review: review)
        if current { status = "Copy verified. Compare again to see remaining changes." }
      } catch {
        if current { status = "Copy not confirmed. Check both folders and compare again." }
      }
    }
  }

  private func requestRemoval() {
    guard ready else { return }
    do { removeRevision = try store.syncPairs(session).revision } catch {
      status = "Reopen sync to check this pair."
    }
  }

  private func remove(_ revision: UUID) {
    guard ready else { return }
    do {
      try store.forgetSyncPair(pair.id, revision: revision, context: session)
      dismiss()
    } catch { status = "Reopen sync to check this pair." }
  }
}

extension String {
  fileprivate var utf8Identity: Data { Data(utf8) }
}
