import RaiunCore
import SwiftUI

struct FolderBackupProfilesView: View {
  @Environment(\.raiunTheme) private var theme
  let session: AccountSearchContext
  @StateObject private var conflicts = BackupConflictDecision()
  @ObservedObject var runs: FolderBackupRunCoordinator
  @Binding var showingSync: Bool
  let photoAccessNeedsPermission: Bool
  let cameraEnabled: Bool
  let requestingPhotoAccess: Bool
  let onCameraBackup: () -> Void
  @State private var managedID: UUID?
  @State private var pairs: SavedSyncPairs?
  @State private var savedPairID: UUID?
  @State private var reviewPair: FolderSyncPair?
  @State private var syncFailure = false
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var snapshot: SavedFolderBackupProfiles?
  @State private var setupScope: ScanDestinationScope?
  @State private var profileAction: ProfileAction?
  @State private var exclusionsEdit: ProfileEdit?
  @State private var initialEdit: ProfileEdit?
  @State private var mediaTypeEdit: ProfileEdit?
  @State private var dateOrganizationEdit: ProfileEdit?
  @State private var task: Task<Void, Never>?
  @State private var inspected: Inspection?
  @State private var approval: FolderBackupProfile?
  @State private var uploading: Task<FolderBackupSummary, Error>?
  @State private var summary: CompletedRun?
  @State private var failure: String?
  @State private var visible = true

  private struct ProfileEdit: Identifiable {
    let id = UUID()
    let profile: FolderBackupProfile
    let revision: UUID
  }

  private struct Inspection {
    let id = UUID()
    let plan: FolderBackupPreparation
    let revision: UUID
  }

  private struct CompletedRun {
    let profileID: UUID
    let result: FolderBackupSummary
  }

  private enum ProfileAction: Identifiable {
    case remove(FolderBackupProfile)
    case confirmDestination(FolderBackupProfile, OrdinaryFolderDestination, UUID)

    var id: UUID {
      switch self {
      case .remove(let profile), .confirmDestination(let profile, _, _): profile.id
      }
    }
  }

  private var current: Bool {
    guard visible else { return false }
    if store.isUITest { return store.searchContextIsCurrent(session) }
    return (try? store.folderBackupsAccount(session)) != nil
  }

  private var ready: Bool {
    !store.isUITest && current && scenePhase == .active && task == nil && uploading == nil
      && !runs.running
  }

  private var canInspectAutomaticRun: Bool {
    runs.automaticPairID != nil && current && scenePhase == .active && task == nil
      && uploading == nil
  }

  var body: some View {
    List {
      if current {
        Section {
          Picker("Backup & sync", selection: $showingSync) {
            Text("Backups").tag(false)
            Text("Two-way sync").tag(true)
          }
          .pickerStyle(.segmented)
          .disabled(
            task != nil || uploading != nil || (runs.running && !canInspectAutomaticRun)
              || requestingPhotoAccess
          )
          .listRowBackground(Color.clear)
          .listRowInsets(EdgeInsets())
        } footer: {
          if !showingSync {
            Text("Copy new files to the cloud. Existing files stay as they are.")
              .textCase(nil)
          }
        }
        if showingSync {
          syncRows
        } else {
          backupRows
        }
      }
    }
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .accessibilityIdentifier("settings.backups.hub")
    .modifier(BackupConflictPrompt(conflicts: conflicts))
    .navigationTitle("Backup & sync")
    .navigationBarTitleDisplayMode(.inline)
    .opaqueNavigationBarOnModernIOS()
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if current {
        RaiunCompactAddButton(
          title: showingSync ? "Add sync" : "Add backup",
          identifier: showingSync ? "settings.sync.add" : "settings.backups.folder",
          isEnabled: ready && setupScope == nil && sceneID != nil, action: openSetup)
      }
    }
    .toolbar {
      if !showingSync {
        ToolbarItem(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise") { load() }
            .disabled(!ready)
            .accessibilityIdentifier("settings.backups.refresh")
        }
      }
    }
    .alert(item: $profileAction) { action in
      switch action {
      case .remove(let profile):
        Alert(
          title: Text("Remove backup profile?"),
          message: Text("Raiun will forget the saved backup settings for \(profile.name)."),
          primaryButton: .destructive(Text("Remove")) { remove(profile) },
          secondaryButton: .cancel())
      case .confirmDestination(let profile, let destination, let revision):
        Alert(
          title: Text("Confirm backup destination?"),
          message: Text("Use the open folder \(destination.folderName) for \(profile.name)."),
          primaryButton: .default(Text("Confirm")) {
            confirmDestination(profile, destination: destination, revision: revision)
          },
          secondaryButton: .cancel())
      }
    }
    .confirmationDialog(
      "Back up the reviewed files?",
      isPresented: Binding(
        get: { approval != nil }, set: { if !$0 { approval = nil } }),
      titleVisibility: .visible, presenting: approval
    ) { profile in
      Button("Start backup") { startBackup(profile) }
      Button("Cancel", role: .cancel) {}
    } message: { profile in
      Text(
        "Raiun will upload missing files for \(profile.name) while this screen is open. Existing files stay as they are."
      )
    }
    .sheet(item: $setupScope, onDismiss: openSavedPair) { scope in
      if showingSync {
        FolderBackupSetupView(syncScope: scope) { id in
          guard setupScope?.id == scope.id, ready else { return }
          savedPairID = id
        }
      } else {
        FolderBackupSetupView(settingsScope: scope) {
          guard setupScope?.id == scope.id, ready else { return }
          load()
        }
      }
    }
    .sheet(item: $reviewPair, onDismiss: loadSyncPairs) { pair in
      FolderSyncReviewView(pair: pair, session: session, runs: runs)
    }
    .onChange(of: showingSync) { _, sync in
      if sync { loadSyncPairs() }
    }
    .sheet(item: $exclusionsEdit) { edit in
      FolderBackupExclusionsEditor(
        profile: edit.profile,
        canSave: { ready && exclusionsEdit?.id == edit.id },
        save: { value in
          guard ready, exclusionsEdit?.id == edit.id else {
            throw FolderBackupProfileError.changed
          }
          let updated = try store.updateFolderBackupExclusions(
            value, profileID: edit.profile.id, session: session, expectedRevision: edit.revision)
          inspected = nil
          approval = nil
          summary = nil
          failure = nil
          snapshot = updated
          exclusionsEdit = nil
        })
    }
    .sheet(item: $initialEdit) { edit in
      InitialBackupEditor(profile: edit.profile) { mode in
        guard ready, initialEdit?.id == edit.id, let saved = snapshot,
          saved.revision == edit.revision
        else { throw FolderBackupProfileError.changed }
        let account = try store.folderBackupsAccount(session)
        let profile = edit.profile
        let updated = try await store.network {
          try profile.preparingInitialBackup(mode, account: account)
        }
        try Task.checkCancellation()
        guard ready, initialEdit?.id == edit.id else { throw FolderBackupProfileError.changed }
        snapshot = try store.updateFolderBackupProfiles(
          saved.profiles.map { $0.id == profile.id ? updated : $0 }, session: session,
          expectedRevision: edit.revision)
        approval = nil
        inspected = nil
        summary = nil
        failure = nil
        initialEdit = nil
      }
    }
    .sheet(item: $mediaTypeEdit) { edit in
      FolderBackupMediaTypeEditor(
        profile: edit.profile,
        canSave: { ready && mediaTypeEdit?.id == edit.id },
        save: { value in
          guard ready, mediaTypeEdit?.id == edit.id else { throw FolderBackupProfileError.changed }
          let updated = try store.updateFolderBackupMediaType(
            value, profileID: edit.profile.id, session: session, expectedRevision: edit.revision)
          inspected = nil
          approval = nil
          summary = nil
          failure = nil
          snapshot = updated
          mediaTypeEdit = nil
        })
    }
    .sheet(item: $dateOrganizationEdit) { edit in
      FolderBackupDateOrganizationEditor(
        profile: edit.profile,
        canSave: { ready && dateOrganizationEdit?.id == edit.id },
        save: { value in
          guard ready, dateOrganizationEdit?.id == edit.id else {
            throw FolderBackupProfileError.changed
          }
          let updated = try store.updateFolderBackupDateOrganization(
            value, profileID: edit.profile.id, session: session, expectedRevision: edit.revision)
          inspected = nil
          approval = nil
          summary = nil
          failure = nil
          snapshot = updated
          dateOrganizationEdit = nil
        })
    }
    .onChange(of: runs.automaticPairID) { _, _ in
      if showingSync { loadSyncPairs() }
    }
    .task(id: ready) {
      if ready && snapshot == nil { load() }
      if (ready || canInspectAutomaticRun) && showingSync { loadSyncPairs() }
    }
    .onAppear { visible = true }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background {
        invalidate()
      } else if phase == .inactive {
        // Foreground work must be reviewed again. Keep the tab and draft.
        task?.cancel()
        uploading?.cancel()
        inspected = nil
        approval = nil
        profileAction = nil
      }
    }
    .onDisappear {
      visible = false
      invalidate()
    }
  }

  private func loadSyncPairs() {
    guard ready || canInspectAutomaticRun, showingSync else { return }
    do {
      pairs = try store.syncPairs(session)
      syncFailure = false
    } catch {
      pairs = nil
      syncFailure = true
    }
  }

  private func openSavedPair() {
    defer { savedPairID = nil }
    guard ready, showingSync, let id = savedPairID else { return }
    loadSyncPairs()
    reviewPair = pairs?.pairs.first { $0.id == id }
  }

  @ViewBuilder private var syncRows: some View {
    Section {
      Text("Compare two folders, then choose new files to copy in either direction.")
        .fixedSize(horizontal: false, vertical: true)
        .raiunSettingsRowSurface()
      if syncFailure {
        Button("Couldn’t load sync pairs. Try again.", action: loadSyncPairs)
          .disabled(!ready)
      } else if pairs?.pairs.isEmpty != false {
        Text("No sync pairs yet.")
          .foregroundStyle(theme.mutedText)
          .accessibilityIdentifier("settings.sync.empty")
          .raiunSettingsRowSurface()
        addSourceButton("Add sync pair")
      }
      ForEach(pairs?.pairs ?? []) { pair in
        Button {
          reviewPair = pair
        } label: {
          HStack {
            VStack(alignment: .leading, spacing: 6) {
              FolderSyncLabels(pair: pair)
              if runs.automaticPairID == pair.id {
                Label(
                  pair.syncsEdits
                    ? LocalizedStringKey("Running automatic sync…")
                    : "Downloading new cloud files…",
                  systemImage: pair.syncsEdits
                    ? "arrow.triangle.2.circlepath" : "arrow.down.circle"
                )
                .font(.caption)
              } else {
                if runs.waitingForStableEdit.contains(pair.id) {
                  Label("Waiting for a stable device edit", systemImage: "clock").font(.caption)
                }
                if runs.automaticReviewNeeded.contains(pair.id) {
                  Text("Automatic transfers need review. Compare files to check both folders.")
                    .font(.caption)
                }
              }
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(theme.mutedText)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!ready && !(canInspectAutomaticRun && runs.automaticPairID == pair.id))
        .raiunSettingsRowSurface()
      }
    } footer: {
      Text(
        "Saving a pair does not start a transfer. Compare files to review changes or turn on automatic transfers."
      )
    }
  }

  @ViewBuilder private var backupRows: some View {
    Section {
      Button(action: onCameraBackup) {
        Label {
          VStack(alignment: .leading, spacing: 4) {
            Text("Camera backup")
            if photoAccessNeedsPermission {
              Text("Allow Photos access").font(.caption).foregroundStyle(theme.mutedText)
            }
          }
          .fixedSize(horizontal: false, vertical: true)
        } icon: {
          Image(systemName: "photo.on.rectangle").accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
      }
      .disabled(!cameraEnabled || !ready)
      .accessibilityIdentifier("settings.backups.camera")
      .raiunSettingsRowSurface()
    }
    if let failure { Text(verbatim: failure).fixedSize(horizontal: false, vertical: true) }
    if task != nil {
      ProgressView("Checking the selected folder…")
      Button("Cancel check", role: .cancel) { task?.cancel() }
    }
    if store.isUITest || snapshot?.profiles.isEmpty == true {
      Section("Folder backups") {
        Text(
          "Choose a folder on this device and where to back it up in the cloud."
        )
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("settings.backups.empty")
        .raiunSettingsRowSurface()
        addSourceButton("Add backup")
      }
    } else if let snapshot {
      ForEach(snapshot.profiles) { profile in profileSection(profile) }
    }
  }

  private func addSourceButton(_ title: LocalizedStringKey) -> some View {
    Button(title, systemImage: "plus", action: openSetup)
      .disabled(!ready || setupScope != nil || sceneID == nil)
      .raiunSettingsRowSurface()
  }

  private func openSetup() {
    guard ready, setupScope == nil, let sceneID else { return }
    do {
      setupScope = try store.folderBackupDestinationScope(session: session, scene: sceneID)
    } catch {
      if showingSync {
        syncFailure = true
      } else {
        failure = Self.message(error)
      }
    }
  }

  private func profileSection(_ profile: FolderBackupProfile) -> some View {
    Section {
      let expanded = managedID == profile.id
      let canManage = ready || canDisableAutomaticUpload(profile)
      Button {
        guard canManage else { return }
        managedID = expanded ? nil : profile.id
      } label: {
        HStack(spacing: 12) {
          VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: profile.name).font(.headline).foregroundStyle(Color.primary)
            Text(verbatim: profile.space.destinationLabel(for: profile.destination))
            Text(profile.mediaType.title)
            if profile.unmeteredOnly { Text("Unmetered network only") }
            if profile.paused { Text("Paused") }
            if profile.needsReview && inspected?.plan.profileID != profile.id {
              Text("Review again")
            }
          }
          .font(.subheadline)
          .foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 0)
          Text(expanded ? LocalizedStringKey("Done") : "Manage")
            .foregroundStyle(theme.accent)
            .fixedSize(horizontal: false, vertical: true)
        }
        .contentShape(Rectangle())
      }
      .disabled(!canManage)
      .accessibilityIdentifier("backup.manage.\(profile.id)")
      .raiunSettingsRowSurface()
      if expanded { profileControls(profile) }
    }
  }

  @ViewBuilder private func profileControls(_ profile: FolderBackupProfile) -> some View {
    if let destination = store.backupConfirmationDestination(for: profile),
      let revision = snapshot?.revision
    {
      Button("Confirm destination") {
        profileAction = .confirmDestination(profile, destination, revision)
      }
      .disabled(!ready)
    } else if profile.destinationItemID == nil {
      Text("Open the backup destination in Files, then return here to confirm it.")
        .fixedSize(horizontal: false, vertical: true)
    }
    if let inspected, inspected.plan.profileID == profile.id {
      BackupCandidateReview(plan: inspected.plan, profile: profile)
        .id(inspected.id)
      Text("\(inspected.plan.excludedEntries) excluded entries")
      Text("\(inspected.plan.skippedSpecialEntries) skipped special entries")
      if profile.initialBackup == .newFilesOnly {
        LabeledContent("Items excluded at setup", value: inspected.plan.existingAtSetup.formatted())
      }
      if profile.mediaType != .allFiles {
        Text("\(inspected.plan.filteredFiles) files outside the selected type")
      }
      Button("Back up now") { approval = profile }
        .disabled(!ready || inspected.plan.candidates.isEmpty)
    }
    Button {
      guard ready, let revision = snapshot?.revision else { return }
      initialEdit = ProfileEdit(profile: profile, revision: revision)
    } label: {
      LabeledContent("Initial backup") { Text(profile.initialBackup.title) }
    }
    .disabled(!ready)
    .accessibilityIdentifier("backup.edit-initial.\(profile.id)")
    foregroundStatus(profile.id)
    Button {
      guard ready, let revision = snapshot?.revision else { return }
      approval = nil
      dateOrganizationEdit = ProfileEdit(profile: profile, revision: revision)
    } label: {
      LabeledContent("Date folders") {
        Text(FolderBackupDateOrganizationPicker.label(for: profile.dateOrganization))
      }
    }
    .disabled(!ready)
    .accessibilityIdentifier("backup.edit-date-organization.\(profile.id)")
    let hasReview = inspected?.plan.profileID == profile.id
    let showReminder = profile.needsReview && !hasReview
    let reviewTitle: LocalizedStringKey = showReminder ? "Review again" : "Review source files"
    Button(reviewTitle) { inspect(profile) }
      .disabled(!ready || profile.paused || profile.destinationItemID == nil)
    if showReminder {
      Button("Dismiss review reminder") { dismissReviewReminder(profile) }.disabled(!ready)
    }
    Button {
      guard ready, let revision = snapshot?.revision else { return }
      approval = nil
      mediaTypeEdit = ProfileEdit(profile: profile, revision: revision)
    } label: {
      LabeledContent("Files to back up") { Text(profile.mediaType.title) }
    }
    .disabled(!ready)
    .accessibilityIdentifier("backup.edit-media-type.\(profile.id)")
    Button("Edit exclusions") {
      guard ready, let revision = snapshot?.revision else { return }
      approval = nil
      exclusionsEdit = ProfileEdit(profile: profile, revision: revision)
    }
    .disabled(!ready)
    .accessibilityIdentifier("backup.edit-exclusions.\(profile.id)")
    Toggle(
      "Unmetered network only",
      isOn: Binding(
        get: { profile.unmeteredOnly },
        set: { setUnmeteredOnly($0, profile: profile) })
    )
    .disabled(!ready)
    .accessibilityIdentifier("backup.unmetered.\(profile.id)")
    if !profile.paused && profile.destinationItemID != nil {
      Toggle(
        "Check for backup files automatically",
        isOn: Binding(
          get: { profile.scheduledCheckID != nil },
          set: { setScheduledCheck($0, profile: profile) })
      )
      .disabled(!ready)
      .accessibilityIdentifier("backup.scheduled-check.\(profile.id)")
      if profile.automaticUploadID == nil {
        Text(
          "Raiun checks the saved source about every 15 minutes while open and unlocked. With App Lock off, iOS can also allow a background check. Uploads require your review."
        )
        .font(.caption)
        .foregroundStyle(theme.mutedText)
      }
      AutomaticBackupUploadToggle(
        enabled: Binding(
          get: { profile.automaticUploadID != nil },
          set: { setAutomaticUpload($0, profile: profile) }),
        folderCreationEnabled: Binding(
          get: { profile.allowsAutomaticFolderCreation },
          set: { setAutomaticFolderCreation($0, profile: profile) }),
        canToggle: ready || canDisableAutomaticUpload(profile),
        canToggleFolderCreation: ready
          || (profile.allowsAutomaticFolderCreation && canDisableAutomaticUpload(profile)),
        identifier: "backup.automatic-upload.\(profile.id)")
      if let id = profile.scheduledRunID {
        BackupCheckScheduleStatus(schedule: store.backupCheckSchedule, id: id)
      }
    }
    Button(profile.paused ? "Resume" : "Pause") { toggle(profile) }.disabled(!ready)
    Button("Remove profile", role: .destructive) { profileAction = .remove(profile) }
      .disabled(!ready)
  }

  @ViewBuilder private func foregroundStatus(_ profileID: UUID) -> some View {
    if scenePhase == .active {
      if let uploading, let health = runs.folderHealth,
        health.matches(profileID: profileID, accountID: session.account.id)
      {
        FolderBackupHealthView(health: health, library: store.library)
        foregroundScope
        Button("Stop backup", role: .cancel) { uploading.cancel() }
          .accessibilityIdentifier("backup.foreground.stop")
      } else if let summary, summary.profileID == profileID {
        Text("\(summary.result.uploaded) files backed up")
        Text("\(summary.result.alreadyPresent) destinations already occupied")
        if summary.result.identical > 0 {
          Text("\(summary.result.identical) identical files skipped")
        }
        foregroundScope
      }
    }
  }

  private var foregroundScope: some View {
    Text("Status reflects this foreground run. Cloud file integrity is unverified.")
      .font(.caption)
      .foregroundStyle(theme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func load() {
    guard ready else { return }
    inspected = nil
    summary = nil
    failure = nil
    do { snapshot = try store.folderBackupProfiles(session: session) } catch {
      snapshot = nil
      failure = Self.message(error)
    }
  }

  private func toggle(_ profile: FolderBackupProfile) {
    guard ready, let snapshot else { return }
    let changed = snapshot.profiles.map {
      $0.id == profile.id ? $0.withPaused(!profile.paused) : $0
    }
    guard profile.paused else {
      write(changed, expected: snapshot.revision)
      return
    }
    task = Task {
      defer { task = nil }
      do {
        let account = try store.folderBackupsAccount(session)
        try await store.checkBackupAgainstSync(profile, account: account)
        try Task.checkCancellation()
        guard current, scenePhase == .active else { return }
        write(changed, expected: snapshot.revision)
      } catch {
        if current && !Task.isCancelled { failure = Self.message(error) }
      }
    }
  }

  private func remove(_ profile: FolderBackupProfile) {
    guard ready, let snapshot else { return }
    write(snapshot.profiles.filter { $0.id != profile.id }, expected: snapshot.revision)
  }

  private func canDisableAutomaticUpload(_ profile: FolderBackupProfile) -> Bool {
    guard let consent = profile.automaticUploadID else { return false }
    return current && scenePhase == .active && store.backupCheckSchedule.runningUpload == consent
  }

  private func setAutomaticUpload(_ enabled: Bool, profile: FolderBackupProfile) {
    guard ready || (!enabled && canDisableAutomaticUpload(profile)),
      let revision = snapshot?.revision
    else { return }
    do {
      snapshot = try store.setFolderBackupAutomaticUpload(
        enabled, profileID: profile.id, session: session, expectedRevision: revision)
      inspected = nil
      approval = nil
      failure = nil
    } catch {
      failure = Self.message(error)
    }
  }

  private func setAutomaticFolderCreation(_ enabled: Bool, profile: FolderBackupProfile) {
    guard ready || (!enabled && canDisableAutomaticUpload(profile)),
      let revision = snapshot?.revision, let consent = profile.automaticUploadID
    else { return }
    do {
      snapshot = try store.setFolderBackupAutomaticFolderCreation(
        enabled, profileID: profile.id, session: session, expectedRevision: revision,
        expectedAutomaticUploadID: consent)
      inspected = nil
      approval = nil
      failure = nil
    } catch {
      failure = Self.message(error)
    }
  }

  private func setScheduledCheck(_ enabled: Bool, profile: FolderBackupProfile) {
    guard ready, let revision = snapshot?.revision else { return }
    do {
      snapshot = try store.setFolderBackupScheduledCheck(
        enabled, profileID: profile.id, session: session, expectedRevision: revision)
      inspected = nil
      approval = nil
      failure = nil
    } catch {
      failure = Self.message(error)
    }
  }

  private func setUnmeteredOnly(_ value: Bool, profile: FolderBackupProfile) {
    guard ready, let revision = snapshot?.revision else { return }
    do {
      snapshot = try store.updateFolderBackupUnmeteredOnly(
        value, profileID: profile.id, session: session, expectedRevision: revision)
      approval = nil
      inspected = nil
      summary = nil
      failure = nil
    } catch { failure = Self.message(error) }
  }

  private func write(_ values: [FolderBackupProfile], expected: UUID?) {
    failure = nil
    inspected = nil
    summary = nil
    do {
      snapshot = try store.updateFolderBackupProfiles(
        values, session: session, expectedRevision: expected)
    } catch { failure = Self.message(error) }
  }

  private func inspect(_ profile: FolderBackupProfile) {
    guard ready, let revision = snapshot?.revision, !profile.paused,
      profile.destinationItemID != nil
    else { return }
    failure = nil
    inspected = nil
    summary = nil
    let pending: SavedFolderBackupProfiles
    do {
      pending = try store.setFolderBackupReviewRequired(
        true, profileID: profile.id, session: session, expectedRevision: revision)
    } catch {
      failure = Self.message(error)
      return
    }
    snapshot = pending
    guard let expected = pending.revision else { return }
    task = Task {
      defer { task = nil }
      do {
        let account = try store.folderBackupsAccount(session)
        let work = Task.detached(priority: .utility) {
          try FolderBackupPreparation.inspect(profile, account: account)
        }
        let result = try await withTaskCancellationHandler {
          try await work.value
        } onCancel: {
          work.cancel()
        }
        try Task.checkCancellation()
        guard current, scenePhase == .active,
          try store.folderBackupProfiles(session: session).revision == expected
        else { throw FolderBackupProfileError.changed }
        if result.candidates.isEmpty {
          snapshot = try store.setFolderBackupReviewRequired(
            false, profileID: profile.id, session: session, expectedRevision: expected)
        }
        inspected = Inspection(plan: result, revision: expected)
      } catch {
        if current { failure = Self.message(error) }
      }
    }
  }

  private func dismissReviewReminder(_ profile: FolderBackupProfile) {
    guard ready, let expected = snapshot?.revision else { return }
    failure = nil
    inspected = nil
    summary = nil
    do {
      snapshot = try store.setFolderBackupReviewRequired(
        false, profileID: profile.id, session: session, expectedRevision: expected)
    } catch { failure = Self.message(error) }
  }

  private func confirmDestination(
    _ profile: FolderBackupProfile, destination: OrdinaryFolderDestination, revision: UUID
  ) {
    guard ready, snapshot?.revision == revision else { return }
    failure = nil
    inspected = nil
    summary = nil
    task = Task {
      defer { task = nil }
      do {
        let updated = try await store.confirmFolderBackupDestination(
          profile.id, destination: destination, expectedRevision: revision)
        if current && scenePhase == .active { snapshot = updated }
      } catch {
        if current { failure = Self.message(error) }
      }
    }
  }

  private func startBackup(_ profile: FolderBackupProfile) {
    guard ready, let inspected, inspected.plan.profileID == profile.id else { return }
    failure = nil
    summary = nil
    do {
      let active = try store.startFolderBackup(
        inspected.plan, session: session, revision: inspected.revision, conflicts: conflicts)
      self.inspected = nil
      uploading = active
      Task {
        defer { uploading = nil }
        do {
          let report = try await active.value
          if current && scenePhase == .active {
            summary = CompletedRun(profileID: profile.id, result: report)
            snapshot = try store.setFolderBackupReviewRequired(
              false, profileID: profile.id, session: session, expectedRevision: inspected.revision)
          }
        } catch {
          if current {
            if error is CancellationError {
              failure = "Backup stopped. Review Transfers before running it again."
            } else if profile.unmeteredOnly, error as? CloudError == .network {
              failure = String(
                localized: "Check your unmetered connection before retrying this backup.")
            } else {
              failure = Self.message(error)
            }
          }
        }
      }
    } catch { failure = Self.message(error) }
  }

  private func invalidate() {
    pairs = nil
    savedPairID = nil
    reviewPair = nil
    syncFailure = false
    managedID = nil
    task?.cancel()
    uploading?.cancel()
    snapshot = nil
    setupScope = nil
    inspected = nil
    approval = nil
    summary = nil
    profileAction = nil
    exclusionsEdit = nil
    initialEdit = nil
    mediaTypeEdit = nil
    dateOrganizationEdit = nil
    failure = nil
  }

  private static func message(_ error: Error) -> String {
    if error as? FolderSyncPreview.Failure == .overlap {
      return String(
        localized: "Choose folders that don’t overlap another sync pair or active backup.")
    }
    if error is CancellationError { return "The folder check was cancelled." }
    if error as? FolderBackupProfileError == .destinationNeedsConfirmation {
      return String(localized: "Confirm the backup destination in Files before running it.")
    }
    if let error = error as? FolderBackupSourceError { return error.localizedDescription }
    if let error = error as? FolderBackupProfileError { return error.localizedDescription }
    if let error = error as? FolderBackupPreparationError { return error.localizedDescription }
    if let error = error as? FolderBackupRunError { return error.localizedDescription }
    if error is FileDownloadError || error is CloudError {
      return String(
        localized: "Check the destination and compare files again before retrying this backup.")
    }
    if error as? OAuthSessionError == .refreshRequired { return error.localizedDescription }
    return "Raiun could not check this backup. Review its settings and try again."
  }
}

private struct BackupCandidateReview: View {
  let plan: FolderBackupPreparation
  let profile: FolderBackupProfile
  @State private var page = 0
  private static let pageSize = 12

  var body: some View {
    if plan.candidates.isEmpty {
      Text("No files to back up.")
    } else {
      DisclosureGroup {
        Text("Planned paths only. Raiun checks the destination when you start the backup.")
          .font(.footnote).foregroundStyle(.secondary)
        let start = page * Self.pageSize
        let end = min(start + Self.pageSize, plan.candidates.count)
        ForEach(start..<end, id: \.self) { index in
          let item = plan.candidates[index]
          VStack(alignment: .leading, spacing: 6) {
            Label {
              Text(verbatim: item.source.relativePath.joined(separator: "/"))
            } icon: {
              Image(systemName: "iphone").accessibilityLabel("Device folder")
            }
            Label {
              Text(verbatim: profile.space.destinationLabel(for: item.destination))
            } icon: {
              Image(systemName: "cloud").accessibilityLabel("Cloud folder")
            }
          }
          .font(.subheadline).fixedSize(horizontal: false, vertical: true)
          .accessibilityElement(children: .combine)
        }
        if page > 0 { Button("Previous page") { page -= 1 } }
        if end < plan.candidates.count { Button("Next page") { page += 1 } }
      } label: {
        LabeledContent("Backup candidates", value: plan.candidates.count.formatted())
      }
      .accessibilityIdentifier("backup.candidates")
    }
  }
}
