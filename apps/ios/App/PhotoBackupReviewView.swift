import RaiunCore
import SwiftUI
import UIKit

@MainActor
struct PhotoBackupReviewView: View {
  @Environment(\.raiunTheme) private var theme
  let destination: OrdinaryFolderDestination
  var choice: ChosenScanDestination? = nil
  @ObservedObject var runs: FolderBackupRunCoordinator

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @Environment(\.scenePhase) private var scenePhase
  @State private var reader = PhotoBackupMetadataReader()
  @State private var access: PhotoBackupAccess = .notDetermined
  @State private var from = Calendar.current.date(byAdding: .day, value: -6, to: .now) ?? .now
  @State private var through = Date.now
  @State private var calendar = Calendar.current
  @State private var operation: Task<Void, Never>?
  @State private var requestingPermission = false
  @State private var openingPhotosSettings = false
  @State private var generation = UUID()
  @State private var closed = false
  @State private var reviewed: PhotoBackupReview?
  @State private var confirming = false
  @State private var uploading: Task<FolderBackupSummary, Error>?
  @State private var report: FolderBackupSummary?
  @State private var failure: LocalizedStringKey?
  @State private var loadedSetup = false
  @State private var savedSetup: PhotoBackupSetup?
  @State private var unmeteredOnly = true
  @State private var mediaType: FolderBackupMediaType = .photos
  @State private var dateOrganization = "NONE"
  @State private var reviewedOptions: ReviewOptions?
  @State private var setupFailure = false

  private struct ReviewOptions: Equatable {
    let mediaType: FolderBackupMediaType
    let dateOrganization: String
    let unmeteredOnly: Bool
  }

  private var options: ReviewOptions {
    ReviewOptions(
      mediaType: mediaType, dateOrganization: dateOrganization, unmeteredOnly: unmeteredOnly)
  }

  private var destinationIsCurrent: Bool {
    !closed && store.scanDestinationIsCurrent(destination, choice: choice)
  }

  private var current: Bool { destinationIsCurrent && scenePhase == .active }
  private var idle: Bool {
    current && operation == nil && uploading == nil && !runs.running && !openingPhotosSettings
  }
  private var accessible: Bool { access == .full || access == .limited }
  private var window: PhotoBackupDateWindow? {
    PhotoBackupDateWindow(from: from, through: through, calendar: calendar)
  }
  private var dateOrganizationValid: Bool {
    FolderBackupDateOrganizationPicker.isValid(
      dateOrganization, timeZoneIdentifier: calendar.timeZone.identifier)
  }

  var body: some View {
    NavigationStack {
      Form {
        if destinationIsCurrent && scenePhase == .active {
          Section("Destination") {
            Text(verbatim: destination.session.account.displayName)
            Text(verbatim: destination.session.account.server.host ?? "")
              .font(.caption)
              .foregroundStyle(theme.mutedText)
            Text(verbatim: destination.space.name)
            Text(verbatim: destination.folderName).font(.headline)
          }
          permissionSection
          mediaSection
          Section("Organization") {
            FolderBackupDateOrganizationPicker(selection: $dateOrganization)
          }
          .disabled(!idle)
          networkSection
          dateSection
          savedSetupSection
          if let reviewed { results(Summary(reviewed), canBackUp: !reviewed.candidates.isEmpty) }
          if runs.running {
            ProgressView("Backing up photos and videos…")
            if let uploading { Button("Stop backup", role: .cancel) { uploading.cancel() } }
          }
          if let report {
            Text("\(report.uploaded) files backed up")
            Text("\(report.alreadyPresent) destinations already occupied")
          }
          if let failure { Text(failure).fixedSize(horizontal: false, vertical: true) }
        }
      }
      .environment(\.calendar, calendar)
      .environment(\.timeZone, calendar.timeZone)
      .navigationTitle("Camera backup")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close", action: close) }
      }
      .confirmationDialog(
        "Back up the reviewed files?", isPresented: $confirming,
        titleVisibility: .visible, presenting: reviewed
      ) { review in
        Button("Start backup") { startBackup(review) }
        Button("Cancel", role: .cancel) {}
      } message: { review in
        Text(
          "Copy \(review.candidates.count) original files to \(destination.folderName). Keep Raiun open during backup. Original photos and videos may contain location data, which is included in the backup."
        )
      }
    }
    .onAppear {
      loadSetup()
      refreshAccess()
    }
    .onChange(of: from) { _, _ in invalidate() }
    .onChange(of: through) { _, _ in invalidate() }
    .onChange(of: options) { _, _ in invalidate() }
    .onChange(of: destinationIsCurrent) { _, available in
      if !available && !closed { close() }
    }
    .onChange(of: scenePhase) { _, phase in
      switch phase {
      case .active:
        loadSetup()
        refreshAccess()
      case .inactive:
        clearResult()
        if !requestingPermission && !openingPhotosSettings { invalidate() }
      case .background: close()
      @unknown default: close()
      }
    }
    .onDisappear {
      closed = true
      invalidate()
    }
  }

  private var permissionSection: some View {
    Section("Photos access") {
      switch access {
      case .notDetermined:
        Button("Allow Photos access", action: requestPermission).disabled(!idle)
      case .full:
        Text("Full access to visible photos and videos.")
      case .limited:
        Text("Limited access. Reviews use only the photos and videos you allowed.")
        Button("Open Photos settings", action: openPhotosSettings).disabled(!idle)
        Text(
          "Change your selection under Photos in Settings, then reopen Camera backup to review it."
        )
        .font(.caption)
        .foregroundStyle(theme.mutedText)
      case .restricted:
        Text("This device restricts Photos access.")
      case .denied:
        Text("Photos access is off for Raiun. You can change it in Settings.")
      }
      if requestingPermission { ProgressView("Waiting for Photos permission…") }
    }
  }

  private var dateSection: some View {
    Section {
      DatePicker("From", selection: $from, in: ...Date.now, displayedComponents: .date)
        .disabled(!idle)
      DatePicker("Through", selection: $through, in: ...Date.now, displayedComponents: .date)
        .disabled(!idle)
      if window == nil { Text("Choose a range of 1 to 31 days in date order.") }
      Button("Review", action: review)
        .disabled(!idle || !accessible || window == nil || !dateOrganizationValid)
      if operation != nil && !requestingPermission { ProgressView("Reviewing photo metadata…") }
    } header: {
      Text("Creation dates")
    } footer: {
      Text("Choose up to 31 days, then review the originals available on this device.")
    }
  }

  private var savedSetupSection: some View {
    Section {
      Button("Save camera backup settings") {
        guard idle, window != nil, dateOrganizationValid else { return }
        updateSetup(
          PhotoBackupSetup(
            from: calendar.startOfDay(for: from), through: calendar.startOfDay(for: through),
            timeZoneIdentifier: calendar.timeZone.identifier, dateOrganization: dateOrganization,
            mediaType: mediaType,
            unmeteredOnly: unmeteredOnly))
      }
      .disabled(!idle || window == nil || !dateOrganizationValid)
      if savedSetup != nil {
        Button("Remove saved camera backup settings", role: .destructive) { updateSetup(nil) }
          .disabled(!idle)
      }
      if setupFailure { Text("Could not read or save camera backup settings.") }
    } footer: {
      Text("Reopen Camera backup from this folder to use the settings saved for this account.")
    }
  }

  private func loadSetup() {
    guard current, !loadedSetup else { return }
    loadedSetup = true
    do {
      savedSetup = try store.photoBackupSetup(for: destination, choice: choice)
      setupFailure = false
      if let savedSetup {
        unmeteredOnly = savedSetup.unmeteredOnly
        mediaType = savedSetup.mediaType
        dateOrganization = savedSetup.dateOrganization
      }
      guard let savedSetup, let timeZone = TimeZone(identifier: savedSetup.timeZoneIdentifier),
        savedSetup.through <= .now
      else { return }
      var restoredCalendar = calendar
      restoredCalendar.timeZone = timeZone
      guard
        PhotoBackupDateWindow(
          from: savedSetup.from, through: savedSetup.through, calendar: restoredCalendar) != nil
      else { return }
      calendar = restoredCalendar
      from = savedSetup.from
      through = savedSetup.through
    } catch {
      setupFailure = true
    }
  }

  private var mediaSection: some View {
    Section {
      Picker("Files to back up", selection: $mediaType) {
        ForEach(FolderBackupMediaType.allCases, id: \.self) { type in
          Text(type.title).tag(type)
        }
      }
      .disabled(!idle)
      .accessibilityIdentifier("camera-backup.media-type")
    }
  }

  private func updateSetup(_ setup: PhotoBackupSetup?) {
    guard idle else { return }
    do {
      try store.setPhotoBackupSetup(setup, for: destination, choice: choice)
      savedSetup = setup
      setupFailure = false
    } catch {
      setupFailure = true
    }
  }

  private var networkSection: some View {
    Section {
      Toggle("Unmetered network only", isOn: $unmeteredOnly)
        .disabled(!idle)
      Text("Require an unmetered connection to the server while this backup runs.")
        .font(.caption)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
    } header: {
      Text("Network")
    }
  }

  private func results(_ summary: Summary, canBackUp: Bool) -> some View {
    Section("Review results") {
      if summary.examined == 0 { Text("No files match this review.") }
      LabeledContent("Photos", value: summary.photos.formatted())
      LabeledContent("Videos", value: summary.videos.formatted())
      LabeledContent("Live Photos", value: summary.livePhotos.formatted())
      LabeledContent("Skipped items", value: summary.skipped.formatted())
      Button("Back up now") { confirming = true }.disabled(!idle || !canBackUp)
    }
  }

  private func refreshAccess() {
    guard current else { return }
    let refreshed = reader.statusWithoutPrompt()
    if refreshed != access {
      reviewed = nil
      confirming = false
      uploading?.cancel()
    }
    access = refreshed
  }

  private func openPhotosSettings() {
    guard idle, access == .limited else { return }
    guard reader.statusWithoutPrompt() == .limited else {
      refreshAccess()
      return
    }
    guard let settings = URL(string: UIApplication.openSettingsURLString) else {
      failure = "Open Settings and select Raiun, then Photos, to change your selection."
      return
    }

    invalidate()
    openingPhotosSettings = true
    let token = generation
    Task {
      let accepted = await withCheckedContinuation { continuation in
        openURL(settings) { continuation.resume(returning: $0) }
      }
      guard !closed, generation == token else { return }
      openingPhotosSettings = false
      if accepted || !destinationIsCurrent {
        close()
      } else if current {
        failure = "Open Settings and select Raiun, then Photos, to change your selection."
      }
    }
  }

  private func requestPermission() {
    guard idle, access == .notDetermined else { return }
    clearResult()
    let token = generation
    requestingPermission = true
    operation = Task {
      defer {
        requestingPermission = false
        operation = nil
        refreshAccess()
      }
      do {
        let granted = try await reader.requestAuthorizationFromUserAction {
          current && generation == token
        }
        guard current, generation == token else { return }
        access = granted
      } catch {
        if current && generation == token && !Task.isCancelled {
          failure = "Photos permission could not be checked. Try again."
        }
      }
    }
  }

  private func review() {
    guard idle, accessible, dateOrganizationValid, let window else { return }
    let reviewOptions = options
    clearResult()
    let token = generation
    operation = Task {
      defer {
        operation = nil
        refreshAccess()
      }
      do {
        let account = try store.folderBackupsAccount(destination.session)
        let review = try await reader.reviewFromUserAction(
          account: account, space: destination.space,
          destination: destination.folder, window: window, timeZone: calendar.timeZone,
          mediaType: reviewOptions.mediaType, dateOrganization: reviewOptions.dateOrganization
        ) {
          current && generation == token && options == reviewOptions
        }
        guard current, generation == token, options == reviewOptions else { return }
        reviewed = review
        reviewedOptions = reviewOptions
      } catch {
        guard current, generation == token, !Task.isCancelled else { return }
        switch error as? PhotoBackupReviewError {
        case .limit:
          failure = "This range has too many photos, videos, or file components. Try fewer days."
        case .destinationConflict:
          failure = "Several files would use the same destination. Try fewer days."
        default:
          failure = "Photos or the destination could not be reviewed. Check access and try again."
        }
      }
    }
  }

  private func startBackup(_ review: PhotoBackupReview) {
    guard idle, accessible, reviewed?.id == review.id, review.access == access,
      reviewedOptions == options
    else { return }
    let policy = unmeteredOnly
    clearResult()
    do {
      let work = try store.startPhotoBackup(
        review, unmeteredOnly: policy, destination: destination, choice: choice)
      uploading = work
      Task {
        defer { uploading = nil }
        do {
          let result = try await work.value
          if current { report = result }
        } catch {
          if current {
            failure =
              "Backup stopped. Check Transfers and review the photos again before restarting."
          }
        }
      }
    } catch {
      failure = "Backup could not start. Review the photos and destination again."
    }
  }

  private func clearResult() {
    reviewed = nil
    reviewedOptions = nil
    confirming = false
    report = nil
    failure = nil
  }

  private func invalidate() {
    generation = UUID()
    openingPhotosSettings = false
    operation?.cancel()
    uploading?.cancel()
    clearResult()
  }

  private func close() {
    closed = true
    invalidate()
    dismiss()
  }

  private struct Summary {
    let photos: Int
    let videos: Int
    let livePhotos: Int
    let skipped: Int
    let examined: Int

    init(_ review: PhotoBackupReview) {
      livePhotos = review.candidates.filter { $0.resource.kind == .pairedVideo }.count
      photos = review.candidates.filter { $0.resource.kind == .photo }.count - livePhotos
      videos = review.candidates.filter { $0.resource.kind == .video }.count
      skipped = review.rejected.count
      examined = review.examinedAssets
    }
  }
}
