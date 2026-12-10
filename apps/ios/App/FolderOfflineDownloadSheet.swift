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

  private var current: Bool {
    scenePhase == .active && sceneID == access.scene
      && (try? access.requireCurrent(in: store)) != nil
  }

  private var report: OrdinaryFileBatchDownload.Report? {
    guard let offer, let report = downloads.report, offer.id == report.scopeID else { return nil }
    return report
  }

  private var running: Bool { report != nil && downloads.running }

  var body: some View {
    NavigationStack {
      Form {
        if current {
          Text(verbatim: access.name)
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
          if let offer {
            review(offer)
            if !access.isPinReview && !running { pinAction(offer) }
          } else if failure == nil {
            ProgressView("Checking folder contents…")
          }
          if let failure {
            Text(failure).fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("folder-offline.failure")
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
    .interactiveDismissDisabled(running)
    .task { await prepare() }
    .onChange(of: current, initial: true) { _, available in
      if !available {
        withdraw()
        dismiss()
      }
    }
    .onDisappear { withdraw() }
  }

  @ViewBuilder private func review(_ offer: FolderOfflineDownloadOffer) -> some View {
    if let report {
      Section {
        LabeledContent("Saved offline", value: report.result.saved.formatted())
        LabeledContent("Failed", value: report.result.failed.formatted())
        LabeledContent("Cancelled", value: report.result.cancelled.formatted())
        LabeledContent("Not started", value: report.result.notStarted.formatted())
        if running {
          ProgressView()
          Button("Cancel", role: .cancel) { downloads.cancel(scopeID: offer.id) }
        }
      }
      .accessibilityIdentifier("folder-offline.progress")
    } else if offer.count == 0 {
      Text("No files to download")
    } else {
      Section {
        LabeledContent("Files", value: offer.count.formatted())
        LabeledContent(
          "Size",
          value: ByteCountFormatter.string(fromByteCount: offer.totalBytes, countStyle: .file))
        Button(access.isPinReview ? "Refresh files" : "Download") { start(offer) }
          .disabled(downloads.running || failure != nil)
          .accessibilityIdentifier("folder-offline.confirm")
      } footer: {
        Text(
          access.isPinReview
            ? "Raiun refreshes the reviewed files while the app stays open."
            : "This downloads the reviewed files once while Raiun stays open."
        )
        .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func pinAction(_ offer: FolderOfflineDownloadOffer) -> some View {
    Section {
      if library.offlineFolderPins.contains(where: offer.matches) {
        Label("Pinned for offline", systemImage: "pin.fill")
      } else {
        Button(
          offer.count > 0 && report == nil ? "Pin and download" : "Pin for offline",
          systemImage: "pin"
        ) {
          guard current, self.offer?.id == offer.id else { return }
          do {
            try store.pinReviewedOfflineFolder(offer)
            pinFailure = false
          } catch {
            pinFailure = true
            return
          }
          if offer.count > 0 && report == nil { start(offer) }
        }
        .disabled(downloads.running || failure != nil)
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

  private func start(_ offer: FolderOfflineDownloadOffer) {
    guard current, self.offer?.id == offer.id, report == nil else { return }
    do { try store.startFolderOffline(offer) } catch {
      failure = "Could not start the folder download."
    }
  }

  private func withdraw() {
    guard let offer else { return }
    downloads.cancel(scopeID: offer.id)
    downloads.clearReport(scopeID: offer.id)
  }
}
