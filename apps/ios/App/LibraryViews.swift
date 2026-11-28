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
                ContentUnavailableView("No files saved offline", systemImage: "arrow.down.circle",
                    description: Text("Choose Save offline from a file’s details. Saved files belong to the selected account."))
            } else {
                List(library.offline) { record in
                    Button {
                        do { preview = LocalPreview(url: try library.previewURL(record), title: record.item.name) }
                        catch { library.message = "This saved file could not be opened. Unlock your device and try again." }
                    } label: { FileRow(item: record.item) }
                    .contextMenu {
                        Button("Remove download", systemImage: "trash", role: .destructive) { pendingRemoval = record }
                    }
                }.listStyle(.plain)
            }
        }
        .navigationTitle("Offline").accessibilityIdentifier("screen.offline")
        .sheet(item: $preview) { LocalPreviewView(file: $0) }
        .onChange(of: store.selectedAccount?.id) { _, _ in preview = nil; pendingRemoval = nil }
        .confirmationDialog("Remove downloaded file?", isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
                Button("Remove download", role: .destructive) {
                    if let record = pendingRemoval { pendingRemoval = nil; library.removeOffline(record) }
                }
            } message: { Text("This removes the saved copy from this device. The server file stays available.") }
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
                ContentUnavailableView("No transfers", systemImage: "arrow.up.arrow.down",
                    description: Text("Downloads for this account will appear here."))
            } else {
                List(entries) { entry in
                    VStack(alignment: .leading, spacing: 10) {
                        FileRow(item: entry.item)
                        HStack {
                            Text(status(entry.status)).font(.subheadline)
                            Spacer()
                            if entry.status == .downloading {
                                Button("Cancel", role: .cancel) { library.cancel(entry.id) }
                                    .accessibilityLabel("Cancel download of \(entry.item.name)")
                            }
                        }
                        if entry.status == .downloading {
                            ProgressView(value: Double(entry.received), total: Double(max(entry.item.size ?? 1, 1)))
                                .accessibilityLabel("Download progress")
                        }
                        Text(ByteCountFormatter.string(fromByteCount: entry.received, countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 4)
                }.listStyle(.plain)
            }
        }.navigationTitle("Transfers").accessibilityIdentifier("screen.transfers")
        }

    private func status(_ value: TransferEntry.Status) -> String {
        switch value {
        case .downloading: "Downloading"
        case .completed: "Download complete"
        case .failed: "Download failed — refresh the file and try again"
        case .cancelled: "Cancelled"
        case .interrupted: "Interrupted — refresh the file and try again"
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
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { item }
    }
    final class Item: NSObject, QLPreviewItem {
        let previewItemURL: URL?
        let previewItemTitle: String?
        init(file: LocalPreview) { previewItemURL = file.url; previewItemTitle = file.title }
    }
}
