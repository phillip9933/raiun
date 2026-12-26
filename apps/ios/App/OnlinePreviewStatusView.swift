import SwiftUI

struct OnlinePreviewStatusView: View {
  @Environment(\.raiunTheme) private var theme
  @ObservedObject var model: OnlinePreviewModel
  let accountID: String?
  let onRetry: (UUID) -> Void
  let onCancel: () -> Void

  var body: some View {
    if model.accountID == accountID, !model.cleanupRequired, model.preparing || model.failure != nil
    {
      VStack(alignment: .leading, spacing: 10) {
        if model.preparing {
          Text("Preparing preview").font(.headline)
          Text(model.name).font(.body).fixedSize(horizontal: false, vertical: true)
          ProgressView(value: Double(model.received), total: Double(max(model.length, 1)))
            .accessibilityLabel("Preview download progress")
          Text("\(bytes(model.received)) of \(bytes(model.length))")
            .foregroundStyle(theme.mutedText)
          Button("Cancel preview", role: .cancel, action: onCancel)
            .accessibilityIdentifier("preview.cancel")
        }
        if let failure = model.failure {
          if let target = model.retryTarget { Text(verbatim: target.item.name).font(.headline) }
          Text(failure).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("preview.error")
          HStack {
            Button("Dismiss", action: model.dismissFailure)
              .accessibilityIdentifier("preview.dismiss")
            if let target = model.retryTarget {
              Button("Retry") { onRetry(target.id) }
                .accessibilityIdentifier("preview.retry")
            }
          }.buttonStyle(.bordered).disabled(model.busy)
        }
      }
      .font(.body).frame(maxWidth: .infinity, alignment: .leading)
      .padding().background(Color(.secondarySystemGroupedBackground))
    }
  }

  private func bytes(_ value: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
  }
}

struct OnlinePreviewRecoveryView: View {
  @ObservedObject var model: OnlinePreviewModel
  let onRetry: () -> Void

  var body: some View {
    if model.cleanupRequired {
      VStack(alignment: .leading, spacing: 10) {
        Text("A temporary preview still needs cleanup.")
          .fixedSize(horizontal: false, vertical: true)
        Button("Retry preview cleanup", action: onRetry)
          .buttonStyle(.borderedProminent)
          .disabled(model.busy)
          .accessibilityIdentifier("app.retry-preview-cleanup")
      }
      .font(.body).padding()
    }
  }
}
