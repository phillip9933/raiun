import SwiftUI

@MainActor
struct ExistingEditorTransferDetails: View {
  let transferID: String
  let accountID: String
  let isCurrent: () -> Bool

  @EnvironmentObject private var library: FileLibrary
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase

  private var entry: TransferEntry? {
    guard scenePhase == .active, isCurrent() else { return nil }
    return library.transfers.first {
      $0.id == transferID && $0.accountID == accountID && $0.transferDirection == .upload
    }
  }

  var body: some View {
    NavigationStack {
      Form {
        if let entry {
          Section {
            Text(verbatim: entry.item.name).font(.headline)
            Text(Self.status(entry.status))
            if entry.status.isActive {
              Button("Stop upload", role: .cancel) { library.cancel(entry.id) }
            }
          }
        } else if scenePhase == .active && isCurrent() {
          Text("Transfer details are unavailable.")
        }
      }
      .navigationTitle("Transfers")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { dismiss() }
        }
      }
    }
    .privacySensitive()
  }

  static func status(_ status: TransferEntry.Status) -> LocalizedStringKey {
    switch status {
    case .preparing: "Queued for upload"
    case .downloading: "Downloading"
    case .uploading: "Saving and checking the cloud file…"
    case .completed: "Saved to cloud"
    case .failed, .interrupted: "Needs review"
    case .cancelled: "Upload stopped"
    case .alreadyPresent: "Needs review"
    }
  }
}

@MainActor
struct EditorTransferInlineStatus: View {
  let transferID: String
  let accountID: String
  let result: ScanBatchUpload.Outcome?

  @EnvironmentObject private var library: FileLibrary

  var body: some View {
    Group {
      if let result {
        switch result {
        case .uploaded: Text("Saved to cloud")
        case .notSent: Text("Saved on this phone")
        case .occupied, .unknown: Text("Needs review")
        }
      } else if let entry = library.transfers.first(where: {
        $0.id == transferID && $0.accountID == accountID && $0.transferDirection == .upload
      }) {
        Text(ExistingEditorTransferDetails.status(entry.status))
      }
    }
    .font(.footnote)
    .accessibilityIdentifier("document-editor.save-status")
  }
}
