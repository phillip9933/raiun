import RaiunCore
import SwiftUI

struct OfflineView: View {
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @State private var pendingRemoval: OfflineRecord?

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
    .onChange(of: store.selectedAccount) { _, _ in
      pendingRemoval = nil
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
}

struct TransfersView: View {
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  private var entries: [TransferEntry] {
    library.transfers.filter { $0.accountID == store.selectedAccount?.id }
  }
  var body: some View {
    Group {
      if entries.isEmpty {
        ContentUnavailableView(
          "No transfers", systemImage: "arrow.up.arrow.down",
          description: Text("Uploads and downloads for this account will appear here."))
      } else {
        List(entries) { entry in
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
          }.padding(.vertical, 4)
        }.listStyle(.plain)
      }
    }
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
      case .failed: return "Upload failed — check the destination before trying again"
      case .cancelled: return "Upload cancelled — check the destination before trying again"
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
