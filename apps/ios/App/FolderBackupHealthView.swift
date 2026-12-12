import SwiftUI

struct FolderBackupHealthView: View {
  let health: FolderBackupHealth
  @ObservedObject var library: FileLibrary

  var body: some View {
    let transfer = health.transferID.flatMap { id in library.transfers.first { $0.id == id } }
    let progress = health.transferID.flatMap { library.uploadProgress[$0] }
    VStack(alignment: .leading, spacing: 4) {
      uploadStatus(for: health.phase(entry: transfer, progress: progress))
        .accessibilityIdentifier("backup.foreground.progress")
      Text("\(health.processedCount) of \(health.reviewedCount) reviewed files processed")
        .accessibilityIdentifier("backup.foreground.reviewed-progress")
    }
  }

  @ViewBuilder private func uploadStatus(for phase: FolderBackupHealth.Phase) -> some View {
    switch phase {
    case .working: ProgressView("Backing up files…")
    case .preparing: ProgressView("Preparing upload")
    case .uploading: ProgressView("Upload in progress")
    case .sending(let progress):
      ProgressView("Upload bytes sent", value: Double(progress.sent), total: Double(progress.total))
    case .confirming: ProgressView("Waiting for server confirmation")
    }
  }
}
