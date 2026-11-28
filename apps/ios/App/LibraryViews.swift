import QuickLook
import RaiunCore
import SwiftUI

struct OfflineView: View {
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @State private var preview: LocalPreview?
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
              preview = LocalPreview(url: try library.previewURL(record), title: record.item.name)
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
    .sheet(item: $preview) { LocalPreviewView(file: $0) }
    .onChange(of: store.selectedAccount?.id) { _, _ in
      preview = nil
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
              ProgressView().accessibilityLabel("Upload in progress")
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
    return entry.status == .completed ? "\(bytes) uploaded" : "\(bytes) prepared"
  }

  private func status(_ entry: TransferEntry) -> String {
    if entry.transferDirection == .upload {
      switch entry.status {
      case .preparing: return "Preparing upload"
      case .uploading: return "Uploading"
      case .completed: return "Upload complete"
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
    case .failed: return "Download failed — refresh the file and try again"
    case .cancelled: return "Cancelled"
    case .interrupted: return "Interrupted — refresh the file and try again"
    }
  }
}

private struct LocalPreview: Identifiable {
  let id = UUID()
  let url: URL
  let title: String
}

private struct LocalPreviewView: UIViewControllerRepresentable {
  let file: LocalPreview
  func makeCoordinator() -> Coordinator { Coordinator(file: file) }
  func makeUIViewController(context: Context) -> QLPreviewController {
    let controller = QLPreviewController()
    controller.dataSource = context.coordinator
    return controller
  }
  func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

  final class Coordinator: NSObject, QLPreviewControllerDataSource {
    let item: Item
    init(file: LocalPreview) { item = Item(file: file) }
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int)
      -> any QLPreviewItem
    { item }
  }
  final class Item: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?
    init(file: LocalPreview) {
      previewItemURL = file.url
      previewItemTitle = file.title
    }
  }
}
