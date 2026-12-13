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
      Text(verbatim: pair.space.destinationLabel(for: pair.folder)).font(.body)
      if let date = pair.lastVerifiedCopy {
        Text("Last verified copy: \(date.formatted())")
          .font(.caption).foregroundStyle(theme.mutedText)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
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
  @State private var refreshedPair: FolderSyncPair?
  @State private var pending: FolderSyncPreview.Row?
  @State private var batchReviewID: UUID?
  @State private var batchProgress: (verified: Int, total: Int)?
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
            FolderSyncLabels(pair: refreshedPair ?? pair).raiunSettingsRowSurface()
            Button("Compare files", systemImage: "arrow.left.arrow.right", action: compare)
              .accessibilityIdentifier("sync.compare")
              .disabled(!ready)
              .raiunSettingsRowSurface()
            if task != nil {
              HStack {
                ProgressView()
                if let batchProgress {
                  Text("Verified \(batchProgress.verified) of \(batchProgress.total)")
                } else {
                  Text(comparing ? "Comparing files…" : "Copying file…")
                }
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
      batchReviewID = nil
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
    .sheet(
      isPresented: Binding(
        get: { batchReviewID != nil }, set: { if !$0 { batchReviewID = nil } })
    ) {
      if let review, current, review.preview.id == batchReviewID {
        newFilesReview(review.preview)
      }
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
      if case .offerLocalEdit = row.value {
        Text(
          "Replace \(row.name) in \(pair.space.destinationLabel(for: pair.folder)) with your device edits? Raiun will check that the cloud file still matches the last verified copy."
        )
      } else if case .suggestUpload = row.value {
        Text(
          "Upload \(row.name) to \(pair.space.destinationLabel(for: pair.folder))? Avoid simultaneous changes. Some servers may replace a file created at the same time."
        )
      } else if case .offerCloudRestore = row.value {
        Text(
          "Restore \(row.name) to \(pair.space.destinationLabel(for: pair.folder)) from the verified device copy? Avoid simultaneous changes. Some servers may replace a file created at the same time."
        )
      } else if case .offerDeviceRestore = row.value {
        Text("Restore the missing file \(row.name) in \(pair.name) from the verified cloud copy?")
      } else if case .offerServerCopy(let conflict) = row.value {
        Text(
          "Save the server version of \(row.name) as \(conflict.destinationName) in \(pair.name)? Both originals will stay in place."
        )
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
    let results = FolderSyncReviewResults(rows: preview.rows)
    Section("Review changes") {
      if preview.rows.isEmpty {
        Text("Both folders are empty.").raiunSettingsRowSurface()
      } else {
        VStack(alignment: .leading, spacing: 3) {
          LabeledContent("Actions available", value: results.actionable.count.formatted())
          LabeledContent("Manual checks", value: results.manualChecks.count.formatted())
          LabeledContent("Up to date", value: results.upToDate.count.formatted())
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .raiunSettingsRowSurface()
        if preview.newFiles.count >= 2 {
          Button("Review new files") { batchReviewID = preview.id }
            .accessibilityIdentifier("sync.reviewNew")
            .disabled(!ready)
            .raiunSettingsRowSurface()
        }
      }
      ForEach(results.orderedRows, id: \.name.utf8Identity) { row in
        let copy = FolderSyncPreview.copy(for: row)
        VStack(alignment: .leading, spacing: 6) {
          Text(verbatim: row.name).fixedSize(horizontal: false, vertical: true)
          if let explanation = explanation(row.value, copy: copy) {
            Text(explanation).font(.footnote).foregroundStyle(theme.mutedText)
          }
          if copy != nil {
            Button(copyLabel(row)) { pending = row }
              .buttonStyle(.borderless).disabled(!ready)
          }
        }
        .raiunSettingsRowSurface()
      }
    }
  }

  private func newFilesReview(_ preview: FolderSyncPreview) -> some View {
    let rows = preview.newFiles
    return NavigationStack {
      List {
        FolderSyncLabels(pair: refreshedPair ?? pair).raiunSettingsRowSurface()
        Section {
          ForEach(rows, id: \.name.utf8Identity) { row in
            VStack(alignment: .leading, spacing: 4) {
              Text(verbatim: row.name).fixedSize(horizontal: false, vertical: true)
              Text(copyLabel(row)).font(.footnote).foregroundStyle(theme.mutedText)
            }
            .raiunSettingsRowSurface()
          }
        } footer: {
          if rows.contains(where: { if case .suggestUpload = $0.value { true } else { false } }) {
            Text(
              "Avoid simultaneous changes. Some servers may replace a file created at the same time."
            )
          }
        }
        Button("Copy new files") { applyNewFiles(preview.id) }
          .accessibilityIdentifier("sync.copyNew")
          .disabled(!ready)
          .raiunSettingsRowSurface()
      }
      .scrollContentBackground(.hidden)
      .background { RaiunSettingsBackground() }
      .navigationTitle("Review new files")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { batchReviewID = nil }
        }
      }
    }
    .privacySensitive()
  }

  private func copyLabel(_ row: FolderSyncPreview.Row) -> LocalizedStringKey {
    if case .suggestUpload = row.value { return "Upload to cloud" }
    if case .offerLocalEdit = row.value { return "Upload device edits" }
    if case .offerDeviceRestore = row.value { return "Restore to device" }
    if case .offerCloudRestore = row.value { return "Restore to cloud" }
    if case .offerServerCopy = row.value { return "Save server copy" }
    return "Download to device"
  }

  private func explanation(
    _ decision: FolderSyncDecision, copy: FolderSyncPreview.Copy?
  ) -> LocalizedStringKey? {
    switch copy {
    case .upload?, .download?: return "New file"
    case .uploadEdit?: return "Edited on this device"
    case .restoreDevice?, .restoreCloud?: return nil
    case .saveServerCopy?, nil: break
    }
    return switch decision {
    case .unchanged: "Up to date"
    case .serverCopySaved: "Server copy saved. Review both originals."
    case .conflict(.noCommonBaseline), .conflict(.bothEdited): "Conflict. Review both copies."
    case .conflict(.previousCopyMissing): "A previous copy is missing. Check both folders."
    case .conflict(.interruptedDownload): "Check the interrupted download."
    case .conflict(.occupied): "Skipped folder, protected item or ambiguous name."
    case .awaitingVerification: "Skipped. This item couldn’t be verified."
    default: "Review both copies. Neither will be replaced."
    }
  }

  private func stop() {
    task?.cancel()
    batchReviewID = nil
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
        guard current else { return }
        refreshedPair = try? store.syncPairs(session).pairs.first { $0.id == pair.id }
        if case .offerServerCopy(let conflict) = row.value {
          status = "Saved \(conflict.destinationName). The originals still need review."
        } else {
          status = "Copy verified. Compare again to see remaining changes."
        }
      } catch {
        if current { status = "Copy not confirmed. Check both folders and compare again." }
      }
    }
  }

  private func applyNewFiles(_ id: UUID) {
    guard ready, let review, batchReviewID == id, review.preview.id == id,
      review.scene == scene, review.context.id == session.id, pair.id == review.pair.id
    else { return }
    let total = review.preview.newFiles.count
    batchReviewID = nil
    self.review = nil
    status = nil
    batchProgress = (0, total)
    task = Task {
      defer {
        task = nil
        batchProgress = nil
      }
      do {
        try await store.applyNewSyncFiles(review: review) { count in
          batchProgress = (count, total)
        }
        if current { status = "New files verified. Compare again to see remaining changes." }
      } catch {
        if current {
          status =
            "Copy stopped. Some files may have been copied. Compare again before continuing."
        }
      }
      if current {
        refreshedPair = try? store.syncPairs(session).pairs.first { $0.id == pair.id }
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

struct FolderSyncReviewResults {
  private(set) var actionable: [FolderSyncPreview.Row] = []
  private(set) var manualChecks: [FolderSyncPreview.Row] = []
  private(set) var upToDate: [FolderSyncPreview.Row] = []

  var orderedRows: [FolderSyncPreview.Row] { actionable + manualChecks + upToDate }

  init(rows: [FolderSyncPreview.Row]) {
    // The comparison already orders names by their original UTF-8 bytes.
    for row in rows {
      if FolderSyncPreview.copy(for: row) != nil {
        actionable.append(row)
      } else if row.value == .unchanged {
        upToDate.append(row)
      } else {
        manualChecks.append(row)
      }
    }
  }
}

extension String {
  fileprivate var utf8Identity: Data { Data(utf8) }
}
