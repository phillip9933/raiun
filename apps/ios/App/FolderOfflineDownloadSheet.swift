import Foundation
import RaiunCore
import SwiftUI

struct FolderOfflineDownloadSheet: View {
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunTheme) private var theme
  let access: FolderOfflineDownloadAccess
  @ObservedObject var downloads: OrdinaryFileBatchDownload
  @State private var offer: FolderOfflineDownloadOffer?
  @State private var failure: LocalizedStringKey?
  @State private var pinFailure = false
  @State private var movedOffset = 0
  @State private var reviewID = UUID()

  private var current: Bool {
    scenePhase == .active && sceneID == access.scene
      && (try? access.requireCurrent(in: store)) != nil
  }

  private var report: OrdinaryFileBatchDownload.Report? {
    guard let offer, let report = downloads.report, offer.id == report.scopeID else { return nil }
    return report
  }

  private var running: Bool { report != nil && downloads.running }
  private var cleanupNeeded: Bool { library.hasPendingDownloadCleanup(accountID: access.accountID) }

  var body: some View {
    NavigationStack {
      Form {
        if current {
          Text(verbatim: access.name)
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
          if cleanupNeeded && !running {
            Label(
              "Close this review, then choose Retry local cleanup in Transfers.",
              systemImage: "exclamationmark.triangle"
            )
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("folder-offline.cleanup-required")
          }
          if let offer {
            review(offer)
            if !access.isPinReview && !running { pinAction(offer) }
          } else if failure == nil {
            ProgressView("Checking folder contents…")
          }
          if let failure {
            Text(failure).fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("folder-offline.failure")
            Button("Review again", action: reviewAgain).disabled(downloads.running)
          }
        }
      }
      .scrollContentBackground(.hidden)
      .background(theme.canvas)
      .navigationTitle(access.isPinReview ? "Refresh pinned folder" : "Download folder once")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { dismiss() }.disabled(running)
        }
      }
    }
    .accessibilityIdentifier("screen.folder-offline")
    .privacySensitive()
    .interactiveDismissDisabled(running)
    .task(id: reviewID) {
      movedOffset = 0
      await prepare()
    }
    .onChange(of: current, initial: true) { _, available in
      if !available {
        withdraw()
        dismiss()
      }
    }
    .onDisappear { withdraw() }
  }

  @ViewBuilder private func review(_ offer: FolderOfflineDownloadOffer) -> some View {
    let currentPlan = report != nil && !running ? offer.currentPlan(in: library.offline) : nil
    let movedFiles = currentPlan?.movedFiles ?? offer.movedFiles
    if let report {
      let saved =
        running
        ? offer.savedCount + report.result.saved : currentPlan?.savedCount
      let incomplete = currentPlan.map { $0.remainingCount > 0 }
      Section {
        if let saved {
          LabeledContent("Saved offline", value: saved.formatted())
        }
        LabeledContent("Failed", value: report.result.failed.formatted())
        LabeledContent("Cancelled", value: report.result.cancelled.formatted())
        LabeledContent("Not started", value: report.result.notStarted.formatted())
        if report.result.cleanupPending && cleanupNeeded {
          Text(
            "The file was saved offline. Use Retry local cleanup to finish removing the previous copy."
          )
          .fixedSize(horizontal: false, vertical: true)
        } else if report.result.publicationUncertain && cleanupNeeded {
          Text(
            "Raiun could not verify whether the file was saved. Retry local cleanup before downloading again."
          )
          .fixedSize(horizontal: false, vertical: true)
        }
        if running, let saved {
          ProgressView(value: Double(saved), total: Double(offer.count)) {
            Text("Saving files offline…")
          }
          Button("Cancel", role: .cancel) { downloads.cancel(scopeID: offer.id) }
        } else if incomplete != false {
          Button(
            incomplete == true ? "Review remaining files" : "Review again", action: reviewAgain
          )
          .disabled(downloads.running || cleanupNeeded)
        }
      } footer: {
        if !running && !cleanupNeeded {
          if incomplete == true {
            Text("Some files are still missing or out of date. Saved copies stay on this device.")
          } else if incomplete == nil {
            Text("Raiun could not verify which files are still missing.")
          }
        }
      }
      .accessibilityIdentifier("folder-offline.progress")
    } else if offer.count == 0 {
      Text("No files to download")
    } else {
      Section {
        LabeledContent("Files", value: offer.count.formatted())
        LabeledContent("Saved offline", value: offer.savedCount.formatted())
        if offer.remainingCount > 0 {
          LabeledContent("Files to download", value: offer.remainingCount.formatted())
          LabeledContent(
            "Size",
            value: ByteCountFormatter.string(fromByteCount: offer.remainingBytes, countStyle: .file)
          )
          Button(access.isPinReview ? "Refresh files" : "Download") { start(offer) }
            .disabled(downloads.running || cleanupNeeded || failure != nil)
            .accessibilityIdentifier("folder-offline.confirm")
        } else if movedFiles.isEmpty {
          Text("All reviewed files are saved offline.")
        }
      } footer: {
        if offer.remainingCount > 0 {
          Text(
            access.isPinReview
              ? "Raiun refreshes the reviewed files while the app stays open."
              : "This downloads the reviewed files once while Raiun stays open."
          )
          .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    if !movedFiles.isEmpty {
      Section {
        LabeledContent("Moved files", value: movedFiles.count.formatted())
        Text("These files changed location. Raiun kept their existing offline copies.")
          .fixedSize(horizontal: false, vertical: true)
        DisclosureGroup("Show files") {
          let pageSize = OrdinaryFileBatchDownloadPolicy.maximumCount
          let start = movedOffset < movedFiles.count ? movedOffset : 0
          let end = min(start + pageSize, movedFiles.count)
          ForEach(start..<end, id: \.self) { index in
            Text(verbatim: offer.relativeLabel(for: movedFiles[index]))
              .font(.subheadline)
              .fixedSize(horizontal: false, vertical: true)
          }
          if start > 0 {
            Button("Previous page") { movedOffset = max(0, start - pageSize) }
          }
          if end < movedFiles.count {
            Button("Next page") { movedOffset = end }
          }
        }
      }
      .accessibilityIdentifier("folder-offline.moved-files")
    }
  }

  private func pinAction(_ offer: FolderOfflineDownloadOffer) -> some View {
    Section {
      if library.offlineFolderPins.contains(where: offer.matches) {
        Label("Pinned for offline", systemImage: "pin.fill")
      } else {
        Button(
          offer.remainingCount > 0 && report == nil ? "Pin and download" : "Pin for offline",
          systemImage: "pin"
        ) {
          guard current, self.offer?.id == offer.id else { return }
          do {
            let pin = try store.pinReviewedOfflineFolder(offer)
            pinFailure = false
            if offer.remainingCount > 0 && report == nil { start(offer, pin: pin) }
          } catch {
            pinFailure = true
          }
        }
        .disabled(downloads.running || cleanupNeeded || failure != nil)
        .accessibilityIdentifier("folder-offline.pin")
      }
      if pinFailure {
        Text("Could not pin this folder.")
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("folder-offline.pin-error")
      }
    } footer: {
      Text("Use Pinned folders in Offline to refresh its downloads while Raiun is open.")
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func prepare() async {
    guard current, offer == nil else { return }
    do {
      let reviewed = try await store.reviewFolderOffline(access)
      guard current, !Task.isCancelled else { return }
      offer = reviewed
    } catch {
      guard current, !Task.isCancelled else { return }
      if error as? OrdinaryPlacementError == .treeLimit {
        failure = "This folder exceeds the offline download limits."
      } else {
        failure = "Could not check this folder for offline download."
      }
    }
  }

  private func start(_ offer: FolderOfflineDownloadOffer, pin: OfflineFolderPin? = nil) {
    guard current, self.offer?.id == offer.id, report == nil else { return }
    do { try store.startFolderOffline(offer, pin: pin) } catch {
      failure = "Could not start the folder download."
    }
  }

  private func reviewAgain() {
    guard current, !downloads.running else { return }
    withdraw()
    offer = nil
    failure = nil
    pinFailure = false
    reviewID = UUID()
  }

  private func withdraw() {
    guard let offer else { return }
    downloads.cancel(scopeID: offer.id)
    downloads.clearReport(scopeID: offer.id)
  }
}
