import Foundation
import RaiunCore
import SwiftUI

/// A revision key alone provides no content authority; Preview performs fresh admission.
struct FileVersionsView: View {
  @Environment(\.raiunTheme) private var theme
  let context: FileVersionsContext
  var onPreview: ((FileVersionPreviewSelection) throws -> Void)? = nil
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @StateObject private var controller = FileVersionsController()
  @State private var openingFailure: String?
  @State private var recovery: Task<Void, Never>?
  @State private var recoveryID: UUID?
  @State private var recoveryStatus: LocalizedStringKey?
  @State private var restoreConfirmation: FileVersionRestoreConfirmation?
  @State private var restoration: Task<Void, Never>?
  @State private var restorationID: UUID?
  @State private var restoreStatus: LocalizedStringKey?
  @State private var refreshAfterRestore = false

  private var busy: Bool { recovery != nil || restoration != nil }

  private var available: Bool {
    scenePhase == .active && controller.phase != .unavailable
      && store.fileVersionsContextIsCurrent(context)
  }

  var body: some View {
    NavigationStack {
      List {
        if available {
          Section {
            VStack(alignment: .leading, spacing: 4) {
              Text(verbatim: context.item.name).font(.headline)
              Text(verbatim: context.session.account.displayName).font(.body)
              Text(verbatim: context.session.account.server.host ?? "")
                .font(.caption).foregroundStyle(theme.mutedText)
                .accessibilityLabel("Server: \(context.session.account.server.host ?? "")")
              Text(verbatim: "Space: \(controller.listing?.space.name ?? context.space.name)")
                .font(.body)
            }
            .fixedSize(horizontal: false, vertical: true)
          }
          Section {
            Text(
              store.isUITest
                ? "Server metadata from the last check. Restore and download are unavailable here."
                : "Preview opens a temporary copy. You can save eligible text versions to Drafts."
            )
            .font(.body).fixedSize(horizontal: false, vertical: true)
          }
          if recovery != nil {
            Section {
              ProgressView("Saving the version to Drafts…")
              Button("Cancel", role: .cancel, action: cancelRecovery)
            }
          } else if let recoveryStatus {
            Text(recoveryStatus).fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("file-versions.draft-status")
          }
          if restoration != nil {
            Section {
              ProgressView("Restoring the version…")
              Button("Cancel", role: .cancel) { restoration?.cancel() }
            }
          } else if let restoreStatus {
            Text(restoreStatus).fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("file-versions.restore-status")
          }
          if controller.phase == .loading {
            Section {
              ProgressView("Checking version history…")
              Button("Cancel check") { controller.cancel() }
                .accessibilityIdentifier("file-versions.cancel")
            }
          } else if let failure = openingFailure ?? controller.failure {
            Text(verbatim: failure).fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("file-versions.error")
          } else if controller.phase == .cancelled {
            Text("Check cancelled. Use Refresh to check again.")
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("file-versions.cancelled")
          } else if let listing = controller.listing {
            if listing.versions.isEmpty {
              Text("No accessible version records were reported when this file was checked.")
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("file-versions.empty")
            } else {
              ForEach(records(listing)) { record in
                VStack(alignment: .leading, spacing: 4) {
                  Text("Version record \(record.number)").font(.body)
                  if let date = record.version.modifiedAt {
                    Text(date, format: .dateTime.year().month().day().hour().minute())
                      .font(.body)
                  } else {
                    Text("Date unknown").font(.body)
                  }
                  Text(verbatim: size(record.version)).font(.body)
                  if !store.isUITest, onPreview != nil,
                    FileVersionPreviewSelection.eligible(record.version, item: context.item)
                  {
                    Button("Preview", systemImage: "eye") {
                      preview(record.version, from: listing)
                    }
                    .frame(minHeight: 44)
                    .disabled(busy || refreshAfterRestore)
                    .accessibilityLabel("Preview version record \(record.number)")
                    .accessibilityIdentifier("file-versions.preview.\(record.number)")
                  }
                  if !store.isUITest, sceneID != nil,
                    FileVersionDraftRecovery.eligible(record.version, item: context.item)
                  {
                    Button("Save as local draft", systemImage: "doc.badge.plus") {
                      saveDraft(record.version, from: listing)
                    }
                    .frame(minHeight: 44)
                    .disabled(busy || refreshAfterRestore)
                    .accessibilityLabel("Save version record \(record.number) as a draft")
                    .accessibilityIdentifier("file-versions.draft.\(record.number)")
                  }
                  if let sceneID, store.offersVersionRestore(record.version, context: context) {
                    Button("Restore version…", systemImage: "arrow.counterclockwise") {
                      reviewRestore(record, listing: listing, scene: sceneID)
                    }
                    .frame(minHeight: 44)
                    .disabled(busy || refreshAfterRestore)
                    .accessibilityLabel("Restore version record \(record.number)")
                    .accessibilityIdentifier("file-versions.restore.\(record.number)")
                  }
                }
                .buttonStyle(.borderless)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("file-versions.record.\(record.number)")
              }
            }
          }
        } else {
          Text(AccountFileVersionsError.unavailable.localizedDescription)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("file-versions.unavailable")
        }
      }
      .accessibilityIdentifier("file-versions.list")
      .safeAreaInset(edge: .bottom) {
        Button(action: close) {
          Text("Close").font(.body).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.borderedProminent).tint(Color(uiColor: .label))
        .disabled(restoration != nil)
        .accessibilityIdentifier("file-versions.close")
        .padding().background(.bar)
      }
      .navigationTitle("Version history")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
            .disabled(!available || controller.phase == .loading || busy || refreshAfterRestore)
            .accessibilityIdentifier("file-versions.refresh")
        }
      }
    }
    .interactiveDismissDisabled(restoration != nil || refreshAfterRestore)
    .alert(
      "Replace the current server file?",
      isPresented: Binding(
        get: { restoreConfirmation != nil },
        set: { if !$0 { restoreConfirmation = nil } }),
      presenting: restoreConfirmation
    ) { review in
      Button("Replace with this version", role: .destructive) { startRestore(review) }
      Button("Cancel", role: .cancel) {}
    } message: { review in
      Text(
        "Version record \(review.recordNumber) will replace the current server contents of “\(context.item.name)”. Your local drafts and offline copies stay on this device."
      )
    }
    .task(id: scenePhase) {
      guard store.fileVersionsContextIsCurrent(context) else {
        invalidateAndDismiss()
        return
      }
      // Initial inactive rendering must not consume the one idle load opportunity.
      if available && controller.phase == .idle && openingFailure == nil { refresh() }
    }
    .onChange(of: store.fileVersionsContextIsCurrent(context)) { _, current in
      if !current { invalidateAndDismiss() }
    }
    .onChange(of: controller.phase) { _, phase in
      if phase == .unavailable { invalidateAndDismiss() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { invalidateAndDismiss() }
    }
    .onDisappear {
      cancelRestoration()
      cancelRecovery()
      controller.invalidate()
    }
  }

  private func refresh() {
    guard available, controller.phase != .loading, !busy, !refreshAfterRestore else { return }
    openingFailure = nil
    recoveryStatus = nil
    do {
      let services: FileVersionsServices
      #if DEBUG
        if let fixture = try FileVersionsUITestFixture.services(store: store, context: context) {
          services = fixture
        } else {
          services = try store.fileVersionsServices(context: context)
        }
      #else
        services = try store.fileVersionsServices(context: context)
      #endif
      controller.load(using: services)
    } catch {
      guard available else {
        invalidateAndDismiss()
        return
      }
      openingFailure =
        (error as? AccountFileVersionsError)?.localizedDescription
        ?? "Version history could not be checked. Close it and try again."
    }
  }

  private func preview(_ version: RemoteFileVersion, from listing: FileVersionListing) {
    guard available, !busy, !refreshAfterRestore, let onPreview else { return }
    do {
      let selection = try FileVersionPreviewSelection(
        context: context, listing: listing, version: version)
      try onPreview(selection)
      close()
    } catch {
      openingFailure = "This version could not be previewed. Refresh Version history and try again."
    }
  }

  private func saveDraft(_ version: RemoteFileVersion, from listing: FileVersionListing) {
    guard available, !busy, !refreshAfterRestore, let sceneID else { return }
    guard
      let selection = try? FileVersionPreviewSelection(
        context: context, listing: listing, version: version)
    else {
      recoveryStatus =
        "This version could not be saved as a draft. Refresh Version history and try again."
      return
    }
    let id = UUID()
    recoveryID = id
    recoveryStatus = nil
    recovery = Task {
      defer {
        if recoveryID == id {
          recovery = nil
          recoveryID = nil
        }
      }
      do {
        try await store.saveVersionAsLocalDraft(selection, scene: sceneID) {
          available && recoveryID == id
        }
        guard available, recoveryID == id, !Task.isCancelled else { return }
        recoveryStatus = "Version saved to Drafts. Open Drafts from Transfers to edit it."
      } catch {
        guard available, recoveryID == id, !Task.isCancelled else { return }
        recoveryStatus =
          "This version could not be saved as a draft. Refresh Version history and try again."
      }
    }
  }

  private func reviewRestore(
    _ record: Record, listing: FileVersionListing, scene: AppLockSceneState.ID
  ) {
    guard available, !busy, !refreshAfterRestore else { return }
    restoreStatus = nil
    do {
      restoreConfirmation = try store.reviewVersionRestore(
        record.version, number: record.number, listing: listing, context: context, scene: scene)
    } catch is VersionRestoreAdmissionError {
      restoreStatus = "Finish or recover pending edits and uploads before restoring a version."
    } catch {
      restoreStatus = "This version could not be checked for restore. Refresh Version history."
    }
  }

  private func startRestore(_ review: FileVersionRestoreConfirmation) {
    guard available, !busy, !refreshAfterRestore else { return }
    restoreConfirmation = nil
    restorationID = review.id
    restoration = Task {
      defer {
        if restorationID == review.id {
          restoration = nil
          restorationID = nil
        }
      }
      do {
        let result = try await store.restoreVersion(review) {
          available && restorationID == review.id
        }
        guard available, restorationID == review.id else { return }
        switch result {
        case .replaced:
          refreshAfterRestore = true
          restoreStatus = "Version restored. Close Version history to refresh the file list."
        case .alreadyCurrent:
          restoreStatus = "The current server file already contains these bytes."
        }
      } catch {
        guard available, restorationID == review.id else { return }
        switch error {
        case FileVersionRestoreError.outcomeUncertain:
          refreshAfterRestore = true
          restoreStatus =
            "Raiun could not verify the restore. Close Version history and check the current server file before trying again."
        case FileVersionRestoreError.staleTarget:
          refreshAfterRestore = true
          restoreStatus =
            "The file or account changed. Close Version history and check the current server file."
        case is CancellationError:
          restoreStatus = "Restore cancelled before sending the replacement."
        case is VersionRestoreAdmissionError:
          restoreStatus = "Finish or recover pending edits and uploads before restoring a version."
        default:
          refreshAfterRestore = true
          restoreStatus =
            "The replacement was not sent. Close Version history and check the current server file."
        }
      }
    }
  }

  private func cancelRestoration() {
    restoreConfirmation = nil
    restorationID = nil
    restoration?.cancel()
    restoration = nil
  }

  private func cancelRecovery() {
    recoveryID = nil
    recovery?.cancel()
    recovery = nil
  }

  private func close() {
    let refresh = refreshAfterRestore && available
    cancelRestoration()
    cancelRecovery()
    controller.invalidate()
    openingFailure = nil
    dismiss()
    if refresh {
      Task {
        guard store.fileVersionsContextIsCurrent(context) else { return }
        await store.refreshFolder()
      }
    }
  }

  private func invalidateAndDismiss() { close() }

  private struct Record: Identifiable {
    let number: Int
    let version: RemoteFileVersion
    var id: Data { Data(version.id.utf8) }
  }

  private func records(_ listing: FileVersionListing) -> [Record] {
    listing.versions.enumerated().map {
      Record(number: $0.offset + 1, version: $0.element)
    }
  }

  private func size(_ version: RemoteFileVersion) -> String {
    guard let size = version.size else { return "Size unknown" }
    return size == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
  }
}
