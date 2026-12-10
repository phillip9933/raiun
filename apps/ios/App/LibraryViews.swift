import RaiunCore
import SwiftUI

struct OfflineView: View {
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var pendingRemoval: OfflineRecord?
  @State private var textDraftAccess: NewTextDraftAccess?
  @State private var showTextDraftError = false
  @State private var noteAccess: LocalOCNoteAccess?
  @State private var showLocalNoteError = false

  var body: some View {
    Group {
      if library.offline.isEmpty {
        ContentUnavailableView(
          "No files saved offline", systemImage: "arrow.down.circle",
          description: Text(
            "Choose Save offline from a file’s details. Saved files belong to the selected account."
          ))
      } else {
        List(library.offline) { record in
          Button {
            do {
              try store.presentLocalPreview(record)
            } catch let error as LocalPreviewError {
              library.message = error.localizedDescription
            } catch let error as AccountRecentsError {
              library.message = error.localizedDescription
            } catch {
              library.message =
                "This saved file could not be opened. Unlock your device and try again."
            }
          } label: {
            FileRow(item: record.item)
          }
          .contextMenu {
            Button("Remove download", systemImage: "trash", role: .destructive) {
              pendingRemoval = record
            }
          }
        }.listStyle(.plain)
      }
    }
    .navigationTitle("Offline").accessibilityIdentifier("screen.offline")
    .toolbar {
      if store.selectedAccount != nil && !store.isUITest {
        ToolbarItem(placement: .topBarTrailing) {
          Menu("Offline actions", systemImage: "ellipsis.circle") {
            Button("Drafts", systemImage: "doc.text") { openTextDrafts() }
              .accessibilityIdentifier("offline.text-drafts")
            Button("Open local note", systemImage: "note.text") { openLocalNote() }
              .accessibilityIdentifier("offline.open-local-note")
          }
          .accessibilityIdentifier("offline.actions")
          .disabled(
            scenePhase != .active || !store.contentIsReady || store.recoveryRequired
              || store.recoveryInProgress)
        }
      }
    }
    .sheet(item: $textDraftAccess) { LocalTextDraftsView(access: $0) }
    .sheet(item: $noteAccess) { LocalOCNoteView(access: $0) }
    .alert("Drafts", isPresented: $showTextDraftError) {
      Button("Close", role: .cancel) {}
    } message: {
      Text(LocalTextDraftsView.listFailure)
    }
    .alert("Local note", isPresented: $showLocalNoteError) {
      Button("Close", role: .cancel) {}
    } message: {
      Text("This local note could not be opened.")
    }
    .onChange(of: store.selectedAccount) { _, _ in
      pendingRemoval = nil
    }
    .onChange(of: store.contextGeneration) { _, _ in
      clearTextDrafts()
      noteAccess = nil
      showLocalNoteError = false
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active {
        clearTextDrafts()
        showLocalNoteError = false
      }
    }
    .confirmationDialog(
      "Remove downloaded file?",
      isPresented: Binding(
        get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
    ) {
      Button("Remove download", role: .destructive) {
        if let record = pendingRemoval {
          pendingRemoval = nil
          library.removeOffline(record)
        }
      }
    } message: {
      Text("This removes the saved copy from this device. The server file stays available.")
    }
  }

  private func openTextDrafts() {
    guard scenePhase == .active else { return }
    do {
      let access = try store.openLocalTextDrafts(ownerScene: sceneID)
      guard store.isLocalTextDraftAccessCurrent(access) else { return }
      textDraftAccess = access
    } catch {
      showTextDraftError = true
    }
  }

  private func openLocalNote() {
    guard scenePhase == .active else { return }
    do {
      noteAccess = try store.captureLocalOCNoteAccess(ownerScene: sceneID)
    } catch {
      showLocalNoteError = true
    }
  }

  private func clearTextDrafts() {
    showTextDraftError = false
    textDraftAccess = nil
  }
}

struct TransfersView: View {
  @Environment(\.raiunTheme) private var theme
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @Environment(\.scenePhase) private var scenePhase
  @State private var pendingCancellation: CancellationScope?
  @State private var historyClearTask: Task<Void, Never>?
  @State private var filters = TransferListFilters()
  @Environment(\.dynamicTypeSize) private var textSize

  private enum BulkAction: Equatable {
    case cancel, cancelConflicts, clear

    var label: LocalizedStringKey {
      switch self {
      case .cancel: "Cancel active transfers"
      case .cancelConflicts: "Cancel upload conflicts"
      case .clear: "Clear transfers"
      }
    }

    var title: LocalizedStringKey {
      switch self {
      case .cancel: "Cancel active transfers?"
      case .cancelConflicts: "Cancel upload conflicts?"
      case .clear: "Clear transfers?"
      }
    }
  }

  private struct CancellationScope {
    let id = UUID()
    let action: BulkAction
    let accountID: String
    let generation: UUID
    let admission: AppLockController.Admission
    let conflicts: FileLibrary.UploadConflictCancellation?
  }

  private var entries: [TransferEntry] {
    library.transfers.filter { $0.accountID == store.selectedAccount?.id }
  }
  var body: some View {
    let filtered = filteredEntries
    VStack(spacing: 0) {
      if entries.isEmpty {
        ContentUnavailableView(
          "No transfers", systemImage: "arrow.up.arrow.down",
          description: Text("Uploads and downloads for this account will appear here."))
      } else {
        List {
          Section {
            transferFilters
              .listRowBackground(theme.canvas)
              .listRowSeparator(.hidden)
          }
          if filtered.isEmpty {
            ContentUnavailableView {
              Label("No matching transfers", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
              Text("Choose different filters to see this account’s transfers.")
            } actions: {
              Button("Reset filters") { filters = TransferListFilters() }
                .accessibilityIdentifier("transfers.reset-filters")
            }
            .listRowBackground(theme.canvas)
            .listRowSeparator(.hidden)
          } else {
            transferSection("Active & queued", rows: filtered.filter { $0.status.isActive })
            transferSection("History", rows: filtered.filter { !$0.status.isActive })
          }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
      }
    }
    .background(theme.canvas)
    .safeAreaInset(edge: .bottom) {
      if let accountID = store.selectedAccount?.id,
        library.pendingLocalRecoveryAccounts.contains(accountID)
      {
        Button("Retry local cleanup") {
          library.retryLocalCleanup(accountID: accountID) {
            try UploadPickerCopies.shared.retryFailed(accountID: accountID)
          }
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("transfers.retry-local-cleanup")
        .padding()
      }
    }
    .navigationTitle("Transfers").accessibilityIdentifier("screen.transfers")
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        if entries.contains(where: { $0.status.isActive }) {
          Button("Cancel active transfers", systemImage: "xmark.circle") { confirm(.cancel) }
            .accessibilityIdentifier("transfers.cancel-active")
        }
      }
      ToolbarItem(placement: .topBarTrailing) {
        if let accountID = store.selectedAccount?.id,
          library.hasCancellableUploadConflicts(accountID: accountID)
        {
          Button("Cancel upload conflicts", systemImage: "exclamationmark.circle") {
            confirm(.cancelConflicts)
          }
          .disabled(historyClearTask != nil)
          .accessibilityIdentifier("transfers.cancel-upload-conflicts")
        }
      }
      ToolbarItem(placement: .topBarTrailing) {
        if entries.contains(where: { $0.status.isActive || $0.canClearHistory }) {
          Button("Clear transfers", systemImage: "trash") { confirm(.clear) }
            .disabled(historyClearTask != nil)
            .accessibilityIdentifier("transfers.clear")
        }
      }
    }
    .onChange(of: store.contextGeneration) { _, _ in
      clearPresentation()
      filters = TransferListFilters()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { clearPresentation() }
    }
    .onDisappear { clearPresentation() }
    .confirmationDialog(
      pendingCancellation?.action.title ?? "Cancel active transfers?",
      isPresented: Binding(
        get: { pendingCancellation != nil }, set: { if !$0 { pendingCancellation = nil } }),
      titleVisibility: .visible,
      presenting: pendingCancellation
    ) { scope in
      Button(scope.action.label, role: .destructive) { perform(scope) }
    } message: { scope in
      switch scope.action {
      case .cancel:
        Text(
          "This stops uploads and downloads in progress for the selected account. The server may have already saved an upload. Check its destination before trying again."
        )
      case .cancelConflicts:
        Text(
          "Mark uploads blocked by existing destination files as cancelled. They stay in transfer history until you clear them."
        )
      case .clear:
        Text(
          "Stop active transfers for this account and remove finished entries from history? Uploads with uncertain results and entries that need attention stay visible. Saved files stay available."
        )
      }
    }
  }

  private var filteredEntries: [TransferEntry] {
    let now = Date()
    let calendar = Calendar.current
    return entries.filter { filters.matches($0, now: now, calendar: calendar) }
  }

  private var transferFilters: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let account = store.selectedAccount {
        Text(account.displayName).font(.subheadline).fontWeight(.semibold)
          .fixedSize(horizontal: false, vertical: true)
        Text(account.server.host ?? "").font(.caption).foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
      }
      LazyVGrid(
        columns: textSize.isAccessibilitySize
          ? [GridItem(.flexible())] : [GridItem(.flexible()), GridItem(.flexible())],
        alignment: .leading, spacing: 8
      ) {
        filterPicker("Direction", selection: $filters.direction, id: "direction")
        filterPicker("File type", selection: $filters.fileType, id: "type")
        filterPicker("Status", selection: $filters.status, id: "status")
        filterPicker("Date started", selection: $filters.date, id: "date")
      }
      Text("Cancel and clear actions apply to all transfers for this account, including hidden results.")
        .font(.caption).foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal).padding(.vertical, 8)
  }

  private func filterPicker<Choice: TransferFilterChoice>(
    _ title: LocalizedStringKey, selection: Binding<Choice>, id: String
  ) -> some View {
    Picker(title, selection: selection) {
      ForEach(Array(Choice.allCases), id: \.self) { choice in
        Text(choice.label).tag(choice)
      }
    }
    .pickerStyle(.menu)
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    .accessibilityIdentifier("transfers.filter.\(id)")
  }

  @ViewBuilder
  private func transferSection(_ title: LocalizedStringKey, rows: [TransferEntry]) -> some View {
    if !rows.isEmpty {
      Section(title) {
        ForEach(rows) { entry in
          transferRow(entry)
        }
      }
    }
  }

  private func transferRow(_ entry: TransferEntry) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      FileRow(item: entry.item)
      HStack {
        Text(status(entry)).font(.subheadline)
        Spacer()
        if entry.status.isActive {
          Button("Cancel", role: .cancel) { library.cancel(entry.id) }
            .accessibilityLabel(
              "Cancel \(entry.transferDirection == .upload ? "upload" : "download") of \(entry.item.name)"
            )
        }
      }
      if entry.status == .downloading {
        ProgressView(
          value: Double(entry.received), total: Double(max(entry.item.size ?? 1, 1))
        )
        .accessibilityLabel("Download progress")
      } else if entry.status == .preparing {
        if let total = entry.totalBytes {
          ProgressView(value: Double(entry.received), total: Double(max(total, 1)))
            .accessibilityLabel("Upload preparation progress")
        } else {
          ProgressView().accessibilityLabel("Preparing upload")
        }
      } else if entry.status == .uploading {
        if let progress = library.uploadProgress[entry.id], progress.total > 0 {
          ProgressView(value: Double(progress.sent), total: Double(progress.total))
            .accessibilityLabel("Upload bytes sent")
        } else {
          ProgressView().accessibilityLabel("Upload in progress")
        }
      }
      Text(byteSummary(entry))
        .font(.caption).foregroundStyle(.secondary)
    }
    .padding(.vertical, 4)
    .listRowBackground(theme.surface)
    .listRowSeparatorTint(theme.divider)
  }

  private func confirm(_ action: BulkAction) {
    guard scenePhase == .active, store.contentIsReady, !store.recoveryRequired,
      !store.recoveryInProgress, let account = store.selectedAccount,
      let admission = try? store.appLock.captureAdmission()
    else { return }
    if action == .clear, !canClear(accountID: account.id) { return }
    var conflicts: FileLibrary.UploadConflictCancellation?
    if action == .cancelConflicts {
      guard historyClearTask == nil,
        let capture = library.captureUploadConflictCancellation(
          accountID: account.id, admission: admission)
      else { return }
      conflicts = capture
    }
    pendingCancellation = CancellationScope(
      action: action, accountID: account.id, generation: store.contextGeneration,
      admission: admission, conflicts: conflicts)
  }

  private func perform(_ scope: CancellationScope) {
    guard pendingCancellation?.id == scope.id, scenePhase == .active, contextIsCurrent(scope)
    else { return }
    pendingCancellation = nil
    switch scope.action {
    case .cancel:
      library.cancelActiveTransfers(accountID: scope.accountID, admission: scope.admission)
    case .cancelConflicts:
      if historyClearTask == nil, let conflicts = scope.conflicts {
        library.cancelUploadConflicts(conflicts)
      }
    case .clear:
      guard historyClearTask == nil, canClear(accountID: scope.accountID),
        let request = library.captureHistoryClear(
          accountID: scope.accountID, admission: scope.admission)
      else { return }
      historyClearTask = Task {
        await library.clearHistory(request) {
          contextIsCurrent(scope) && !store.folderBackupRuns.running
        }
        if !Task.isCancelled { historyClearTask = nil }
      }
    }
  }

  private func contextIsCurrent(_ scope: CancellationScope) -> Bool {
    store.contentIsReady && !store.recoveryRequired && !store.recoveryInProgress
      && store.contextGeneration == scope.generation && store.selectedAccount?.id == scope.accountID
      && store.appLock.accepts(scope.admission)
  }

  private func canClear(accountID: String) -> Bool {
    if store.folderBackupRuns.running {
      library.message = String(localized: "Finish or stop the backup before clearing transfers.")
      return false
    }
    if library.pendingLocalRecoveryAccounts.contains(accountID) {
      library.message = String(localized: "Finish local cleanup before clearing transfers.")
      return false
    }
    return true
  }

  private func clearPresentation() {
    pendingCancellation = nil
    historyClearTask?.cancel()
    historyClearTask = nil
  }

  private func byteSummary(_ entry: TransferEntry) -> String {
    let bytes = ByteCountFormatter.string(fromByteCount: entry.received, countStyle: .file)
    guard entry.transferDirection == .upload else { return bytes }
    if entry.status == .uploading, let progress = library.uploadProgress[entry.id] {
      let sent = ByteCountFormatter.string(fromByteCount: progress.sent, countStyle: .file)
      let total = ByteCountFormatter.string(fromByteCount: progress.total, countStyle: .file)
      if progress.total > 0 {
        let percent =
          progress.sent == progress.total
          ? 100 : min(99, Int(Double(progress.sent) / Double(progress.total) * 100))
        return "\(sent) of \(total) sent (\(percent)%)"
      }
      return "\(sent) sent"
    }
    return entry.status == .completed ? "\(bytes) uploaded" : "\(bytes) prepared"
  }

  private func status(_ entry: TransferEntry) -> String {
    if entry.transferDirection == .upload {
      switch entry.status {
      case .preparing: return "Preparing upload"
      case .uploading:
        if let progress = library.uploadProgress[entry.id], progress.total > 0,
          progress.sent == progress.total
        {
          return "Waiting for server confirmation"
        }
        return "Uploading"
      case .completed: return "Upload complete"
      case .alreadyPresent: return "Already present in the destination"
      case .failed:
        if entry.isConfirmedUploadConflict {
          return String(localized: "A file with this name already exists in the destination.")
        }
        return "Upload failed — check the destination before trying again"
      case .cancelled:
        if entry.isConfirmedUploadConflict {
          return String(localized: "Upload conflict cancelled")
        }
        return "Upload cancelled — check the destination before trying again"
      case .interrupted: return "Upload interrupted — check the destination before trying again"
      case .downloading: return "Preparing upload"
      }
    }
    switch entry.status {
    case .preparing: return "Preparing"
    case .uploading: return "Uploading"
    case .downloading: return "Downloading"
    case .completed: return "Download complete"
    case .alreadyPresent: return "Already present"
    case .failed: return "Download failed — refresh the file and try again"
    case .cancelled: return "Cancelled"
    case .interrupted: return "Interrupted — refresh the file and try again"
    }
  }
}
