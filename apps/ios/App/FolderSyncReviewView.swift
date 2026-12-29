import RaiunCore
import SwiftUI

struct FolderSyncLabels: View {
  let pair: FolderSyncPair
  var path = FolderSyncPath()
  @Environment(\.raiunTheme) private var theme

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label("Device folder", systemImage: "iphone").font(.caption).foregroundStyle(theme.mutedText)
      Text(verbatim: path.label(relativeTo: pair.name)).font(.headline)
      Label("Cloud folder", systemImage: "cloud").font(.caption).foregroundStyle(theme.mutedText)
      Text(verbatim: path.label(relativeTo: pair.space.destinationLabel(for: pair.folder))).font(
        .body)
      if pair.automaticDownloads == true && path.steps.isEmpty {
        Label(
          pair.syncsEdits
            ? LocalizedStringKey("Automatic sync") : "Automatic downloads",
          systemImage: pair.syncsEdits ? "arrow.triangle.2.circlepath" : "arrow.down.circle"
        )
        .font(.caption).foregroundStyle(theme.mutedText)
      }
      if let date = pair.lastVerifiedCopy {
        Text("Last verified copy: \(date.formatted())")
          .font(.caption).foregroundStyle(theme.mutedText)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
  }
}

/// At most one operation can be in flight. Preflight failures never count as a write.
struct SyncReviewProgress: Equatable {
  let total: Int
  private(set) var verified = 0
  private(set) var unconfirmed = false
  var untouched: Int { total - verified - (unconfirmed ? 1 : 0) }

  mutating func started() { unconfirmed = true }

  mutating func confirmed(_ count: Int) {
    verified = count
    unconfirmed = false
  }
}

enum SyncReviewBackAction: Equatable {
  case waitForTask
  case close
  case parent(compare: Bool)

  init(hasActiveTask: Bool, isRoot: Bool, canCompare: Bool) {
    if hasActiveTask {
      self = .waitForTask
    } else if isRoot {
      self = .close
    } else {
      self = .parent(compare: canCompare)
    }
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
  @State private var path = FolderSyncPath()
  @State private var review: FolderSyncReviewSession?
  @State private var subfolderReview: FolderSyncPreview.SubfolderReview?
  @State private var fileReviewID = UUID()
  @State private var fileBatch: FolderSyncPreview.NewFileBatch?
  @State private var folderProposals: [FolderSyncPreview.FolderProposal]?
  @State private var folderConfirmation: FolderConfirmation?
  @State private var refreshedPair: FolderSyncPair?
  @State private var automaticDownloadsAvailable = true
  @State private var automaticDownloadsConfirmation: UUID?
  @State private var allowBackground = false
  @State private var requiresCharging = false
  @State private var syncEdits = false
  @State private var includeMatchingSubfolders = false
  @State private var createDeviceFolders = false
  @State private var enablingAutomaticDownloads = false
  @State private var stoppingAutomaticRun = false
  @State private var pending: FolderSyncPreview.Row?
  @State private var batchReviewID: UUID?
  @State private var checkingMatches = false
  @State private var matchPage = 0
  @State private var batchProgress: SyncReviewProgress?
  @State private var stoppedBatch: SyncReviewProgress?
  @State private var showsAutomation = false
  @State private var removeRevision: UUID?
  @State private var task: Task<Void, Never>?
  @State private var status: LocalizedStringKey?
  @State private var comparing = false
  @State private var creatingFolder = false
  @State private var visible = true

  private struct FolderConfirmation {
    let proposal: FolderSyncPreview.FolderProposal
    let reviewID: UUID
  }

  private var sceneRevision: UUID? {
    scene.flatMap { store.appLock.ownerSceneRevision($0) }
  }

  private var folderConfirmationTitle: LocalizedStringKey {
    folderConfirmation?.proposal.onDevice == true
      ? "Create empty folder on device?"
      : "Create empty folder in the cloud?"
  }

  private var current: Bool {
    visible && phase == .active && sceneRevision != nil && store.searchContextIsCurrent(session)
  }
  private var ready: Bool { current && task == nil && !runs.running }
  private var backAction: SyncReviewBackAction {
    SyncReviewBackAction(hasActiveTask: task != nil, isRoot: path.steps.isEmpty, canCompare: ready)
  }
  private var automaticDownloadsEnabled: Bool { (refreshedPair ?? pair).automaticDownloads == true }
  private var automaticEditsEnabled: Bool { (refreshedPair ?? pair).syncsEdits }
  private var automaticSubfoldersEnabled: Bool {
    (refreshedPair ?? pair).includesMatchingSubfolders
  }
  private var automaticDeviceFoldersEnabled: Bool {
    (refreshedPair ?? pair).createsDeviceFolders
  }
  private var showsEditSettings: Bool {
    automaticDownloadsEnabled ? automaticEditsEnabled : syncEdits
  }
  private var automaticRunIsCurrentPair: Bool { runs.automaticPairID == pair.id }
  private var backgroundExplanation: String {
    String(
      localized:
        "iOS decides when to run. Your sync choices also apply in the background on an unmetered network. Requires an unlocked device and App Lock turned off."
    )
  }
  private var automaticDownloadsScope: String {
    String(
      localized:
        "Every 15 minutes, Raiun checks for new cloud files while the app is active, unlocked and on an unmetered network. It downloads only new files at this folder level. Uploads, edits, deletions, folder creation and existing issues stay manual."
    )
  }
  private var automaticEditsWarning: String {
    String(
      localized:
        "At this folder level, new cloud files download. Cloud edits are saved under a separate filename beside the device original. Raiun can replace cloud contents for previously synced files only after two matching device checks 1 minute to 24 hours apart and if the cloud version is unchanged. New device files, restores, deletions and conflicts stay manual."
    )
  }
  private var matchingSubfoldersScope: String {
    String(
      localized:
        "Raiun checks the root and matching subfolders again before copying. Restores and deletions stay manual."
    )
  }
  private var deviceFoldersScope: String {
    String(
      localized:
        "Matching ordinary cloud folders may be created empty on this device. Their contents wait until the next check. No folders are created in the cloud."
    )
  }
  private var manualFoldersScope: String {
    String(
      localized:
        "Missing folders stay manual. No folders are created automatically on either side."
    )
  }
  private var matchingSubfoldersEditsWarning: String {
    String(
      localized:
        "Cloud edits are saved beside the device original under a separate filename. Device edits can replace a previously synced cloud file only after two matching checks 1 minute to 24 hours apart and if the cloud version is unchanged. New device files and conflicts stay manual."
    )
  }

  private func automationConsent(_ id: UUID) -> some View {
    List {
      Section("Downloads") {
        Text("New cloud files download to this device.")
        if includeMatchingSubfolders {
          Text(matchingSubfoldersScope)
          Text(createDeviceFolders ? deviceFoldersScope : manualFoldersScope)
        } else {
          Text("This folder only")
        }
      }
      if syncEdits {
        Section("Changes on this device") {
          Text(
            "Raiun can replace a previously synced cloud file after two matching device checks 1 minute to 24 hours apart, only if the cloud version is unchanged."
          )
          Text("Cloud edits are saved beside the original on this device.")
        }
      }
      Section("What needs approval") {
        Text("New uploads, restores, deletions and conflicts stay manual.")
        if !syncEdits { Text("Changes to existing files stay manual.") }
      }
      Section("When it runs") {
        Text(
          "Every 15 minutes, Raiun checks while the app is active, unlocked and on an unmetered network."
        )
        if allowBackground { Text(backgroundExplanation) }
        if requiresCharging { Text("Automatic transfers run only while charging.") }
      }
      Section {
        Button(
          syncEdits ? LocalizedStringKey("Turn on automatic sync") : "Turn on automatic downloads"
        ) {
          guard automaticDownloadsConfirmation == id else { return }
          enableAutomaticDownloads(id)
        }
        .disabled(automaticDownloadsReview?.preview.id != id)
        .accessibilityIdentifier("sync.confirmAutomation")
      }
    }
    .navigationTitle("Review automatic sync")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") { automaticDownloadsConfirmation = nil }
      }
    }
  }

  private var automaticDownloadsReview: FolderSyncReviewSession? {
    guard ready, automaticDownloadsAvailable, !automaticDownloadsEnabled, path.steps.isEmpty,
      let review, review.scene == scene, review.sceneRevision == sceneRevision,
      review.context.id == session.id, review.pair.id == pair.id, review.preview.path == path,
      ContinuousClock.now < review.preview.expires
    else { return nil }
    return review
  }

  var body: some View {
    NavigationStack {
      List {
        if current {
          Section {
            FolderSyncLabels(pair: refreshedPair ?? pair, path: path).raiunSettingsRowSurface()
            if let stoppedBatch {
              VStack(alignment: .leading, spacing: 6) {
                Text("Verified \(stoppedBatch.verified) of \(stoppedBatch.total)").font(.headline)
                if stoppedBatch.unconfirmed {
                  Text("One item started but wasn’t verified. Check both folders.")
                }
                Text("Not started: \(stoppedBatch.untouched)")
              }.raiunSettingsRowSurface()
            }
            Button(
              stoppedBatch == nil ? LocalizedStringKey("Compare files") : "Compare again",
              systemImage: "arrow.left.arrow.right"
            ) { compare() }
            .accessibilityIdentifier("sync.compare")
            .disabled(!ready)
            .raiunSettingsRowSurface()
            if task != nil {
              VStack(alignment: .leading, spacing: 8) {
                if let batchProgress {
                  ProgressView(
                    value: Double(batchProgress.verified), total: Double(batchProgress.total)
                  ) {
                    Text("Verified \(batchProgress.verified) of \(batchProgress.total)")
                  }
                } else if enablingAutomaticDownloads {
                  ProgressView("Enabling automatic transfers…")
                } else if creatingFolder {
                  ProgressView("Creating folder…")
                } else {
                  ProgressView(
                    comparing ? LocalizedStringKey("Comparing files…") : "Copying file…")
                }
                Button(action: cancelTask) {
                  Text("Stop").frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
              }
              .raiunSettingsRowSurface()
            }
            if let status {
              Text(status).fixedSize(horizontal: false, vertical: true).raiunSettingsRowSurface()
            }
          } footer: {
            Text("Open a folder to review its files. Hidden files and encrypted items are skipped.")
          }

          if let review, review.sceneRevision == sceneRevision {
            results(review.preview).disabled(review.pair.hasPendingDeviceFolder)
          }

          if path.steps.isEmpty {
            Section {
              if automaticRunIsCurrentPair || runs.automaticReviewNeeded.contains(pair.id) {
                automaticRunStatus
              }
              Button {
                showsAutomation = true
              } label: {
                LabeledContent("Automatic sync") {
                  if !automaticDownloadsAvailable {
                    Text("Unavailable")
                  } else if (refreshedPair ?? pair).hasPendingDeviceFolder {
                    Text("Paused")
                  } else {
                    Text(automaticDownloadsEnabled ? LocalizedStringKey("On") : "Off")
                  }
                  Image(systemName: "chevron.right").accessibilityHidden(true)
                }
              }
              .accessibilityIdentifier("sync.automation")
              .raiunSettingsRowSurface()
            }
            Section {
              Button("Remove sync pair", role: .destructive, action: requestRemoval)
                .disabled(!ready).raiunSettingsRowSurface()
            }
          }
        }
      }
      .confirmationDialog(
        folderConfirmationTitle,
        isPresented: Binding(
          get: { folderConfirmation != nil }, set: { if !$0 { clearFolderProposals() } }),
        titleVisibility: .visible, presenting: folderConfirmation
      ) { confirmation in
        Button("Create folder") {
          createFolders([confirmation.proposal], reviewID: confirmation.reviewID)
        }
        Button("Cancel", role: .cancel) { clearFolderProposals() }
      } message: { confirmation in
        Text(
          "Create an empty folder at \(folderDestination(confirmation.proposal)). Files stay in place."
        )
      }
      .sheet(isPresented: $showsAutomation) {
        if current {
          NavigationStack {
            List { automaticDownloadsSection }
              .navigationTitle("Automatic sync")
              .navigationBarTitleDisplayMode(.inline)
              .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                  Button("Done") { showsAutomation = false }
                }
              }
              .navigationDestination(
                isPresented: Binding(
                  get: { automaticDownloadsConfirmation != nil },
                  set: { if !$0 { automaticDownloadsConfirmation = nil } }
                )
              ) {
                if let id = automaticDownloadsConfirmation { automationConsent(id) }
              }
          }
          .privacySensitive()
        }
      }
      .scrollContentBackground(.hidden)
      .background { RaiunSettingsBackground() }
      .navigationTitle("Two-way sync")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Back") {
            switch backAction {
            case .waitForTask:
              break
            case .close:
              stop()
              dismiss()
            case .parent(let compareParent):
              path = path.parent
              if compareParent {
                compare()
              } else {
                clearComparison()
                stoppedBatch = nil
                status = nil
              }
            }
          }
          .disabled(backAction == .waitForTask)
        }
      }
    }
    .privacySensitive()
    .interactiveDismissDisabled(task != nil)
    .task(id: review?.preview.id) {
      guard let preview = review?.preview else { return }
      do { try await Task.sleep(until: preview.expires, clock: .continuous) } catch { return }
      guard current, review?.preview.id == preview.id else { return }
      cancelTask()
      clearComparison()
      status = "This comparison expired. Compare files again."
    }
    .onChange(of: current) { _, active in
      if active { refreshSyncPair() } else { stop() }
    }
    .onChange(of: scene) { _, _ in stop() }
    .onChange(of: sceneRevision) { _, _ in stop() }
    .onChange(of: includeMatchingSubfolders) { _, included in
      if !included { createDeviceFolders = false }
    }
    .onChange(of: runs.running) { _, running in
      if running {
        clearFolderReview()
        automaticDownloadsConfirmation = nil
      }
    }
    .onChange(of: runs.automaticPairID) { previous, active in
      if active == pair.id {
        if !enablingAutomaticDownloads { cancelTask() }
        clearComparison()
      }
      if previous == pair.id && active != pair.id {
        stoppingAutomaticRun = false
        refreshSyncPair()
      }
    }
    .onAppear {
      visible = true
      refreshSyncPair()
    }
    .onDisappear {
      visible = false
      stop()
    }
    .sheet(
      isPresented: Binding(
        get: { batchReviewID != nil }, set: { if !$0 { dismissBatch() } })
    ) {
      if let review, current, review.sceneRevision == sceneRevision,
        review.preview.id == batchReviewID
      {
        if checkingMatches {
          matchReview(review.preview)
        } else if let fileBatch {
          let token = fileReviewID
          FolderSyncSelectionView(
            pair: refreshedPair ?? pair, path: path, batch: fileBatch,
            ready: ready, cancel: { if token == fileReviewID { dismissBatch() } }
          ) { selection in
            guard token == fileReviewID else { return }
            applySelectedChanges(review.preview.id, batch: fileBatch, selected: selection)
          }
          .id(token)
        } else if let folderProposals {
          let token = fileReviewID
          FolderSyncFolderSelectionView(
            pair: refreshedPair ?? pair, path: path, proposals: folderProposals,
            ready: ready, cancel: { if token == fileReviewID { dismissBatch() } }
          ) { selected in
            guard token == fileReviewID, batchReviewID == review.preview.id else { return }
            createFolders(selected, reviewID: review.preview.id)
          }
          .id(token)
        }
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
          "Replace \(row.name) in \(path.label(relativeTo: pair.space.destinationLabel(for: pair.folder))) with your device edits? Raiun will check that the cloud file still matches the last verified copy."
        )
      } else if case .suggestUpload = row.value {
        Text(
          "Upload \(row.name) to \(path.label(relativeTo: pair.space.destinationLabel(for: pair.folder)))? Avoid simultaneous changes. Some servers may replace a file created at the same time."
        )
      } else if case .offerCloudRestore = row.value {
        Text(
          "Restore \(row.name) to \(path.label(relativeTo: pair.space.destinationLabel(for: pair.folder))) from the verified device copy? Avoid simultaneous changes. Some servers may replace a file created at the same time."
        )
      } else if case .offerCloudRecoveryCopy = row.value {
        Text(
          "Save the verified device copy of \(row.name) under a unique name in \(path.label(relativeTo: pair.space.destinationLabel(for: pair.folder)))? The original cloud path stays untouched."
        )
      } else if case .offerDeviceRestore = row.value {
        Text(
          "Restore the missing file \(row.name) in \(path.label(relativeTo: pair.name)) from the verified cloud copy?"
        )
      } else if case .offerServerCopy(let conflict) = row.value {
        Text(
          "Save the server version of \(row.name) as \(conflict.destinationName) in \(path.label(relativeTo: pair.name))? Both originals will stay in place."
        )
      } else {
        Text("Download \(row.name) to \(path.label(relativeTo: pair.name))?")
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

  @ViewBuilder private var automaticRunStatus: some View {
    if automaticRunIsCurrentPair {
      VStack(alignment: .leading, spacing: 8) {
        ProgressView(
          automaticEditsEnabled
            ? LocalizedStringKey("Running automatic sync…") : "Downloading new cloud files…")
        Button(action: cancelAutomaticRun) {
          Text("Stop").frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("sync.stopAutomaticDownloads")
        .disabled(stoppingAutomaticRun)
      }
      .raiunSettingsRowSurface()
    }
    if runs.automaticReviewNeeded.contains(pair.id) {
      Text("Automatic transfers need review. Compare files to check both folders.")
        .fixedSize(horizontal: false, vertical: true)
        .raiunSettingsRowSurface()
    }
  }

  private var automaticDownloadsSection: some View {
    Section {
      if automaticDownloadsAvailable {
        if automaticDownloadsEnabled {
          if (refreshedPair ?? pair).hasPendingDeviceFolder {
            Text(
              "Automatic sync is paused because a folder could not be verified. Check both folders, turn off automatic transfers, compare files and explicitly turn them on again. Sync will not resume automatically."
            )
            .fixedSize(horizontal: false, vertical: true)
            .raiunSettingsRowSurface()
          }
          if automaticSubfoldersEnabled {
            Text(matchingSubfoldersScope).raiunSettingsRowSurface()
            Text(automaticDeviceFoldersEnabled ? deviceFoldersScope : manualFoldersScope)
              .raiunSettingsRowSurface()
            if !automaticEditsEnabled {
              Text("Only new cloud files download. Changes to existing files stay manual.")
                .raiunSettingsRowSurface()
            }
          }
          if automaticEditsEnabled {
            Text(
              automaticSubfoldersEnabled ? matchingSubfoldersEditsWarning : automaticEditsWarning
            )
            .raiunSettingsRowSurface()
            if runs.waitingForStableEdit.contains(pair.id) {
              Label("Waiting for a stable device edit", systemImage: "clock")
                .raiunSettingsRowSurface()
            }
          }
          if (refreshedPair ?? pair).backgroundConsent != nil {
            Label("Background sync enabled", systemImage: "clock.arrow.circlepath")
              .raiunSettingsRowSurface()
            Text(backgroundExplanation).font(.footnote).raiunSettingsRowSurface()
            if runs.syncRefreshUnavailable {
              Text("iOS could not schedule a background check.").raiunSettingsRowSurface()
            }
          }
          if (refreshedPair ?? pair).requiresCharging {
            Text("Automatic transfers run only while charging.").raiunSettingsRowSurface()
            if runs.waitingForPower.contains(pair.id) {
              Label("Waiting for power", systemImage: "powerplug").raiunSettingsRowSurface()
            }
          }
          Button(
            automaticEditsEnabled
              ? LocalizedStringKey("Turn off automatic sync") : "Turn off automatic downloads",
            action: disableAutomaticDownloads
          )
          .accessibilityIdentifier("sync.disableAutomaticDownloads")
          .disabled(task != nil)
          .raiunSettingsRowSurface()
        } else {
          Toggle("Include matching subfolders", isOn: $includeMatchingSubfolders)
            .accessibilityIdentifier("sync.includeMatchingSubfolders")
            .disabled(!ready || automaticDownloadsConfirmation != nil)
            .raiunSettingsRowSurface()
          if includeMatchingSubfolders {
            Text(matchingSubfoldersScope)
              .font(.footnote).foregroundStyle(theme.mutedText).raiunSettingsRowSurface()
            if automaticDownloadsReview != nil {
              Toggle("Create missing folders on this device", isOn: $createDeviceFolders)
                .accessibilityIdentifier("sync.createDeviceFolders")
                .disabled(automaticDownloadsConfirmation != nil)
                .raiunSettingsRowSurface()
            }
            Text(createDeviceFolders ? deviceFoldersScope : manualFoldersScope)
              .font(.footnote).foregroundStyle(theme.mutedText).raiunSettingsRowSurface()
          }
          Toggle("Sync edits", isOn: $syncEdits)
            .accessibilityIdentifier("sync.syncEdits")
            .disabled(!ready || automaticDownloadsConfirmation != nil)
            .raiunSettingsRowSurface()
          if syncEdits {
            Text(includeMatchingSubfolders ? matchingSubfoldersEditsWarning : automaticEditsWarning)
              .font(.footnote).foregroundStyle(theme.mutedText).raiunSettingsRowSurface()
          }
          Toggle("Allow background sync", isOn: $allowBackground)
            .accessibilityIdentifier("sync.allowBackground")
            .disabled(!ready || automaticDownloadsConfirmation != nil)
            .raiunSettingsRowSurface()
          if allowBackground {
            Text(backgroundExplanation)
              .font(.footnote).foregroundStyle(theme.mutedText).raiunSettingsRowSurface()
          }
          Toggle("Only while charging", isOn: $requiresCharging)
            .accessibilityIdentifier("sync.requiresCharging")
            .disabled(!ready || automaticDownloadsConfirmation != nil)
            .raiunSettingsRowSurface()
          Button("Review automatic sync") {
            automaticDownloadsConfirmation = automaticDownloadsReview?.preview.id
          }
          .accessibilityIdentifier("sync.enableAutomaticDownloads")
          .disabled(automaticDownloadsReview == nil)
          .raiunSettingsRowSurface()
          if automaticDownloadsReview == nil {
            Button("Compare files") {
              showsAutomation = false
              compare()
            }.disabled(!ready)
            Text("Compare files before enabling automatic transfers.")
              .font(.footnote).foregroundStyle(theme.mutedText).raiunSettingsRowSurface()
          }
        }
      } else {
        Button("Reload automatic transfer settings", action: refreshSyncPair)
          .disabled(task != nil)
          .raiunSettingsRowSurface()
      }
      automaticRunStatus
    } header: {
      Text(
        showsEditSettings
          ? LocalizedStringKey("Automatic sync") : "Automatic downloads")
    } footer: {
      if showsEditSettings
        || (automaticDownloadsEnabled ? automaticSubfoldersEnabled : includeMatchingSubfolders)
      {
        Text(
          "Every 15 minutes, Raiun checks while the app is active, unlocked and on an unmetered network."
        )
      } else {
        Text(automaticDownloadsScope)
      }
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
        if let batch = preview.directBatch {
          Button("Select changes") {
            checkingMatches = false
            fileBatch = batch
            batchReviewID = preview.id
          }
          .accessibilityIdentifier("sync.reviewNew")
          .disabled(!ready)
          .raiunSettingsRowSurface()
        }
        if !preview.matchCandidates.isEmpty {
          Button("Check for identical files") {
            matchPage = 0
            fileBatch = nil
            checkingMatches = true
            batchReviewID = preview.id
          }
          .accessibilityIdentifier("sync.reviewMatches")
          .disabled(!ready)
          .raiunSettingsRowSurface()
        }
      }
    }
    if !results.folders.isEmpty {
      Section {
        Button("Compare matching subfolders", systemImage: "folder") {
          compareMatchingSubfolders(preview.id)
        }
        .accessibilityIdentifier("sync.compareMatchingSubfolders")
        .disabled(!ready || path.steps.count >= 64)
        .raiunSettingsRowSurface()
        if let subfolderReview {
          let folderSummaries = subfolderReview.summaries
          if let batch = subfolderReview.batch {
            Button("Select changes in subfolders", systemImage: "checklist") {
              checkingMatches = false
              fileBatch = batch
              batchReviewID = preview.id
            }
            .accessibilityIdentifier("sync.reviewSubfolderFiles")
            .disabled(!ready)
            .raiunSettingsRowSurface()
          }
          if folderSummaries.isEmpty {
            Text("No matching subfolders found.").raiunSettingsRowSurface()
          } else {
            ForEach(folderSummaries.indices, id: \.self) { index in
              summaryButton(folderSummaries[index], reviewID: preview.id)
            }
          }
        } else {
          ForEach(results.folders, id: \.name.utf8Identity) { row in
            Button {
              guard review?.preview.id == preview.id else { return }
              compare(child: row.name)
            } label: {
              HStack {
                Image(systemName: "folder")
                Text(verbatim: row.name)
                Spacer()
                Image(systemName: "chevron.right").accessibilityHidden(true)
              }
            }
            .disabled(!ready || path.steps.count >= 64)
            .raiunSettingsRowSurface()
          }
        }
      } header: {
        Text("Matching subfolders")
      } footer: {
        Text(
          "Compare up to 256 matching folders and 10,000 entries without copying. If the comparison stops, open folders individually."
        )
      }
    }
    if !preview.missingFolders.isEmpty {
      missingFolders(preview.id)
    }
    if !results.orderedRows.isEmpty {
      ForEach(results.orderedRows, id: \.name.utf8Identity) { row in
        let copy = FolderSyncPreview.copy(for: row)
        VStack(alignment: .leading, spacing: 6) {
          Text(verbatim: row.name).fixedSize(horizontal: false, vertical: true)
          if let explanation = explanation(row.value, copy: copy) {
            Text(explanation).font(.footnote).foregroundStyle(theme.mutedText)
          }
          if copy != nil {
            Button {
              pending = row
            } label: {
              Text(copyLabel(row)).fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless).disabled(!ready)
            .accessibilityValue(Text(verbatim: row.name))
          }
        }
        .raiunSettingsRowSurface()
      }
    }
  }

  private func missingFolders(_ reviewID: UUID) -> some View {
    Section {
      Button("Review missing folders", systemImage: "folder.badge.plus") {
        reviewMissingFolders(reviewID)
      }
      .accessibilityIdentifier("sync.reviewMissingFolders")
      .disabled(!ready)
      .raiunSettingsRowSurface()
      if let folderProposals {
        if folderProposals.isEmpty {
          Text("No empty folders can be created.").raiunSettingsRowSurface()
        } else {
          if folderProposals.count > 1 {
            Button("Select folders", systemImage: "checklist") {
              checkingMatches = false
              fileBatch = nil
              batchReviewID = reviewID
            }
            .accessibilityIdentifier("sync.selectFolders")
            .disabled(!ready)
            .raiunSettingsRowSurface()
          }
          ForEach(folderProposals) { proposal in
            Button {
              folderConfirmation = FolderConfirmation(proposal: proposal, reviewID: reviewID)
            } label: {
              let side: LocalizedStringKey = proposal.onDevice ? "Device folder" : "Cloud folder"
              VStack(alignment: .leading, spacing: 3) {
                Text(side).font(.caption)
                Text(verbatim: folderDestination(proposal)).fixedSize(
                  horizontal: false, vertical: true)
              }
            }
            .disabled(!ready)
            .raiunSettingsRowSurface()
          }
        }
      }
    } footer: {
      Text(
        "You can create an empty folder on the missing side. Compare again to review its contents.")
    }
  }

  private func folderDestination(_ proposal: FolderSyncPreview.FolderProposal) -> String {
    let root = proposal.onDevice ? pair.name : pair.space.destinationLabel(for: pair.folder)
    return path.label(relativeTo: root) + " / " + proposal.name
  }

  private func summaryButton(_ summary: FolderSyncPreview.FolderSummary, reviewID: UUID)
    -> some View
  {
    Button {
      guard review?.preview.id == reviewID else { return }
      compare(descendant: summary.path)
    } label: {
      VStack(alignment: .leading, spacing: 3) {
        Text(verbatim: summary.path.steps.map(\.name).joined(separator: " / "))
          .font(.headline)
        LabeledContent("Actions available", value: summary.actions.formatted())
        LabeledContent("Manual checks", value: summary.manualChecks.formatted())
        LabeledContent("Up to date", value: summary.unchanged.formatted())
      }
      .font(.subheadline)
      .fixedSize(horizontal: false, vertical: true)
    }
    .disabled(!ready)
    .raiunSettingsRowSurface()
  }

  private func matchReview(_ preview: FolderSyncPreview) -> some View {
    let rows = preview.matchPage(matchPage)
    return NavigationStack {
      List {
        FolderSyncLabels(pair: refreshedPair ?? pair, path: path).raiunSettingsRowSurface()
        Section {
          ForEach(rows.indices, id: \.self) { index in
            Text(verbatim: rows[index].name).fixedSize(horizontal: false, vertical: true)
              .raiunSettingsRowSurface()
          }
        } footer: {
          Text(
            "Raiun will read the cloud files and compare them with this device. Identical files will be marked up to date. Neither folder will change."
          )
        }
        if preview.matchPageCount > 1 {
          HStack {
            Button("Previous page") { matchPage -= 1 }.disabled(matchPage == 0)
            Spacer()
            Text(verbatim: "\(matchPage + 1) / \(preview.matchPageCount)").monospacedDigit()
            Spacer()
            Button("Next page") { matchPage += 1 }.disabled(matchPage + 1 >= preview.matchPageCount)
          }
          .buttonStyle(.borderless)
          .raiunSettingsRowSurface()
        }
        Button("Check files") { verifyMatches(preview.id) }
          .accessibilityIdentifier("sync.verifyMatches")
          .disabled(!ready)
          .raiunSettingsRowSurface()
      }
      .scrollContentBackground(.hidden)
      .background { RaiunSettingsBackground() }
      .navigationTitle("Check for identical files")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", action: dismissBatch)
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
    if case .offerCloudRecoveryCopy = row.value { return "Save device copy to cloud" }
    if case .offerServerCopy = row.value { return "Save server copy" }
    return "Download to device"
  }

  private func explanation(
    _ decision: FolderSyncDecision, copy: FolderSyncPreview.Copy?
  ) -> LocalizedStringKey? {
    switch copy {
    case .upload?, .download?: return "New file"
    case .uploadEdit?: return "Edited on this device"
    case .restoreDevice?, .restoreCloud?, .saveCloudRecoveryCopy?: return nil
    case .saveServerCopy?, nil: break
    }
    return switch decision {
    case .unchanged: "Up to date"
    case .missingOnDevice: "Folder missing on device"
    case .missingInCloud: "Folder missing in the cloud"
    case .serverCopySaved: "Server copy saved. Review both originals."
    case .cloudRecoveryCopyRecorded(let name, true): "Cloud recovery copy verified as \(name)."
    case .cloudRecoveryCopyRecorded(let name, false):
      "Check \(name) in the cloud. Raiun won’t repeat this upload."
    case .conflict(.noCommonBaseline), .conflict(.bothEdited): "Conflict. Review both copies."
    case .conflict(.previousCopyMissing): "A previous copy is missing. Check both folders."
    case .conflict(.interruptedDownload): "Check the interrupted download."
    case .conflict(.occupied): "Skipped folder, protected item or ambiguous name."
    case .awaitingVerification: "Skipped. This item couldn’t be verified."
    default: "Review both copies. Neither will be replaced."
    }
  }

  private func cancelTask() {
    task?.cancel()
    clearFolderReview()
  }

  private func clearFolderProposals() {
    folderProposals = nil
    folderConfirmation = nil
  }

  private func dismissBatch() {
    batchReviewID = nil
    fileReviewID = UUID()
    fileBatch = nil
    checkingMatches = false
  }

  private func clearFolderReview() {
    dismissBatch()
    subfolderReview = nil
    clearFolderProposals()
  }

  private func clearComparison() {
    clearFolderReview()
    automaticDownloadsConfirmation = nil
    pending = nil
    review = nil
  }

  private func stop() {
    showsAutomation = false
    stoppedBatch = nil
    cancelTask()
    clearComparison()
    createDeviceFolders = false
    removeRevision = nil
    status = nil
  }

  private func refreshSyncPair() {
    guard current else { return }
    do {
      guard let stored = try store.syncPairs(session).pairs.first(where: { $0.id == pair.id })
      else { throw FolderSyncPreview.Failure.stale }
      refreshedPair = stored
      automaticDownloadsAvailable = true
    } catch {
      automaticDownloadsAvailable = false
    }
  }

  private func enableAutomaticDownloads(_ id: UUID) {
    guard let review = automaticDownloadsReview, review.preview.id == id else {
      refreshSyncPair()
      return
    }
    clearComparison()
    status = nil
    showsAutomation = false
    let background = allowBackground
    let charging = requiresCharging
    let edits = syncEdits
    let subfolders = includeMatchingSubfolders
    let createFolders = subfolders && createDeviceFolders
    enablingAutomaticDownloads = true
    task = Task {
      defer {
        task = nil
        enablingAutomaticDownloads = false
      }
      do {
        let updated = try await store.enableAutomaticDownloads(
          review: review, requiresCharging: charging, syncEdits: edits,
          includeMatchingSubfolders: subfolders, createDeviceFolders: createFolders,
          allowBackground: background)
        guard current, sceneRevision == review.sceneRevision else { return }
        allowBackground = false
        refreshedPair = updated
      } catch {
        guard current, sceneRevision == review.sceneRevision else { return }
        refreshSyncPair()
        status = "Couldn’t enable automatic transfers. Compare files and try again."
      }
    }
  }

  private func disableAutomaticDownloads() {
    guard current, task == nil, path.steps.isEmpty,
      automaticDownloadsAvailable, automaticDownloadsEnabled
    else { return }
    clearComparison()
    status = nil
    syncEdits = false
    includeMatchingSubfolders = false
    createDeviceFolders = false
    do {
      showsAutomation = false
      refreshedPair = try store.disableAutomaticDownloads(pair.id, context: session)
    } catch {
      refreshSyncPair()
      status = "Couldn’t disable automatic transfers. Check the pair and try again."
    }
  }

  private func cancelAutomaticRun() {
    guard current, automaticRunIsCurrentPair, !stoppingAutomaticRun else { return }
    stoppingAutomaticRun = true
    runs.cancel()
    refreshSyncPair()
  }

  private func compareMatchingSubfolders(_ id: UUID) {
    guard ready, let review, review.preview.id == id, review.scene == scene,
      review.sceneRevision == sceneRevision, review.context.id == session.id,
      review.preview.path == path, pair.id == review.pair.id,
      ContinuousClock.now < review.preview.expires
    else { return }
    subfolderReview = nil
    status = nil
    comparing = true
    task = Task {
      defer {
        task = nil
        comparing = false
      }
      do {
        let result = try await store.compareMatchingSubfolders(from: review)
        try Task.checkCancellation()
        guard current, scene == review.scene, sceneRevision == review.sceneRevision,
          self.review?.preview.id == id,
          !runs.running, ContinuousClock.now < review.preview.expires
        else { return }
        subfolderReview = result
      } catch {
        if !Task.isCancelled, current, scene == review.scene, self.review?.preview.id == id {
          status = "Couldn’t compare matching subfolders. Open folders individually to review them."
        }
      }
    }
  }

  private func reviewMissingFolders(_ id: UUID) {
    guard ready, let review, review.preview.id == id, review.scene == scene,
      review.sceneRevision == sceneRevision, review.context.id == session.id,
      review.preview.path == path, pair.id == review.pair.id,
      ContinuousClock.now < review.preview.expires
    else { return }
    clearFolderProposals()
    status = nil
    comparing = true
    task = Task {
      defer {
        task = nil
        comparing = false
      }
      do {
        let proposals = try await store.reviewMissingFolders(from: review)
        try Task.checkCancellation()
        guard current, scene == review.scene, sceneRevision == review.sceneRevision,
          self.review?.preview.id == id, !runs.running, ContinuousClock.now < review.preview.expires
        else { return }
        folderProposals = proposals
      } catch {
        if !Task.isCancelled, current, self.review?.preview.id == id {
          status = "Couldn’t review missing folders. Compare files again."
        }
      }
    }
  }

  private func createFolders(_ selected: [FolderSyncPreview.FolderProposal], reviewID: UUID) {
    guard ready, let review, review.preview.id == reviewID, review.scene == scene,
      review.sceneRevision == sceneRevision, review.context.id == session.id,
      review.preview.path == path, pair.id == review.pair.id,
      ContinuousClock.now < review.preview.expires
    else { return }
    clearComparison()
    status = nil
    creatingFolder = true
    let many = selected.count > 1
    batchProgress = SyncReviewProgress(total: selected.count)
    task = Task {
      defer {
        task = nil
        creatingFolder = false
        batchProgress = nil
      }
      do {
        try await store.createMissingFolders(
          selected, review: review,
          didBegin: {
            batchProgress?.started()
          }, didVerify: { batchProgress?.confirmed($0) })
        guard current, sceneRevision == review.sceneRevision else { return }
        status =
          many
          ? "Empty folders created. Compare again to review their contents."
          : "Empty folder created. Compare again to review its contents."
      } catch {
        if current, sceneRevision == review.sceneRevision {
          stoppedBatch = batchProgress
        }
      }
    }
  }

  private func compare(child: String? = nil, descendant: FolderSyncPath? = nil) {
    guard ready, let scene else { return }
    let previous = review
    let requestedPath = path
    if (child != nil || descendant != nil) && previous == nil { return }
    clearComparison()
    createDeviceFolders = false
    stoppedBatch = nil
    status = nil
    comparing = true
    task = Task {
      defer {
        task = nil
        comparing = false
      }
      do {
        let comparison: FolderSyncReviewSession
        if let child, let previous {
          guard previous.preview.path == requestedPath else { throw CancellationError() }
          comparison = try await store.compareSyncChild(child, from: previous)
        } else if let descendant, let previous {
          guard previous.preview.path == requestedPath, previous.scene == scene,
            previous.context.id == session.id, ContinuousClock.now < previous.preview.expires
          else { throw FolderSyncPreview.Failure.stale }
          comparison = try await store.compareFolderSync(
            pair.id, session: session, scene: scene, path: descendant)
          guard comparison.preview.path == descendant,
            comparison.preview.revision == previous.preview.revision,
            comparison.preview.pairID == previous.preview.pairID,
            comparison.sceneRevision == previous.sceneRevision,
            ContinuousClock.now < previous.preview.expires
          else { throw FolderSyncPreview.Failure.stale }
        } else {
          comparison = try await store.compareFolderSync(
            pair.id, session: session, scene: scene, path: requestedPath)
        }
        try Task.checkCancellation()
        guard current, scene == self.scene, comparison.sceneRevision == sceneRevision,
          requestedPath == path
        else { return }
        path = comparison.preview.path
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
      review.preview.path == path, pair.id == review.pair.id
    else { return }
    clearComparison()
    status = nil
    task = Task {
      defer { task = nil }
      do {
        try await store.applyFolderSync(row, review: review)
        guard current else { return }
        refreshedPair = try? store.syncPairs(session).pairs.first { $0.id == pair.id }
        if case .offerServerCopy(let conflict) = row.value {
          status = "Saved \(conflict.destinationName). The originals still need review."
        } else if case .offerCloudRecoveryCopy = row.value {
          status = "Device copy saved in the cloud. Compare again to see its name."
        } else {
          status = "Copy verified. Compare again to see remaining changes."
        }
      } catch {
        if current { status = "Copy not confirmed. Check both folders and compare again." }
      }
    }
  }

  private func verifyMatches(_ id: UUID) {
    let selectedPage = matchPage
    guard ready, checkingMatches, let review, batchReviewID == id, review.preview.id == id,
      review.scene == scene, review.context.id == session.id, review.preview.path == path,
      pair.id == review.pair.id
    else { return }
    clearComparison()
    comparing = true
    status = nil
    task = Task {
      defer {
        task = nil
        comparing = false
      }
      do {
        let count = try await store.verifySyncMatches(review: review, page: selectedPage)
        guard current else { return }
        refreshedPair = try? store.syncPairs(session).pairs.first { $0.id == pair.id }
        status =
          count == 0
          ? "No identical files found. Both folders are unchanged."
          : "Matching files verified. Compare again to see remaining changes."
      } catch {
        if current { status = "Comparison stopped. Check both folders and try again." }
      }
    }
  }

  private func applySelectedChanges(
    _ id: UUID, batch: FolderSyncPreview.NewFileBatch,
    selected: Set<FolderSyncPreview.NewFileChoice.ID>
  ) {
    guard ready, !checkingMatches, !selected.isEmpty, let review,
      batchReviewID == id, review.preview.id == id, fileBatch?.id == batch.id,
      batch.id == id || batch.id == subfolderReview?.batch?.id,
      review.scene == scene, review.sceneRevision == sceneRevision,
      review.context.id == session.id, review.preview.path == path,
      pair.id == review.pair.id, ContinuousClock.now < batch.expires
    else { return }
    let total = selected.count
    clearComparison()
    status = nil
    batchProgress = SyncReviewProgress(total: total)
    task = Task {
      defer {
        task = nil
        batchProgress = nil
      }
      do {
        try await store.applySelectedSyncChanges(
          review: review, batch: batch, selected: selected,
          didBegin: { batchProgress?.started() },
          didVerify: { batchProgress?.confirmed($0) })
        guard current, sceneRevision == review.sceneRevision else { return }
        status = "Changes verified. Compare again to see remaining changes."
      } catch {
        guard current, sceneRevision == review.sceneRevision else { return }
        stoppedBatch = batchProgress
      }
      refreshedPair = try? store.syncPairs(session).pairs.first { $0.id == pair.id }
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
  private(set) var folders: [FolderSyncPreview.Row] = []
  private(set) var actionable: [FolderSyncPreview.Row] = []
  private(set) var manualChecks: [FolderSyncPreview.Row] = []
  private(set) var upToDate: [FolderSyncPreview.Row] = []

  var orderedRows: [FolderSyncPreview.Row] { actionable + manualChecks + upToDate }

  init(rows: [FolderSyncPreview.Row]) {
    // The comparison already orders names by their original UTF-8 bytes.
    for row in rows {
      if row.value == .matchingFolder {
        folders.append(row)
      } else if FolderSyncPreview.copy(for: row) != nil {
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
