#if RAIUN_VAULT_LINKED
  import SwiftUI

  struct VaultCameraStatusView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var model: EncryptedSpaceBrowser
    let presentation: UUID

    var body: some View {
      switch model.cameraAutomation.status {
      case .idle:
        EmptyView()
      case .needsReview:
        Label(
          "Camera backup stopped. Check the setup and interrupted uploads.",
          systemImage: "exclamationmark.triangle")
      case .paused:
        Label("Camera backup paused until the next unlock.", systemImage: "pause.circle")
      case .checking, .uploading, .waiting:
        VStack(alignment: .leading) {
          switch model.cameraAutomation.status {
          case .checking:
            ProgressView("Checking for stable camera files…")
          case .uploading:
            ProgressView("Uploading encrypted camera file…")
          case .waiting(let count):
            LabeledContent("Encrypted camera files verified", value: count.formatted())
            Text("Checking every 15 minutes while this vault is open.")
              .font(.footnote).foregroundStyle(.secondary)
          default: EmptyView()
          }
          Button("Pause until next unlock", systemImage: "pause.circle") {
            model.pauseAutomaticCamera(presentation, in: store)
          }
          .buttonStyle(.borderless)
          .accessibilityIdentifier("vault.camera.pause")
        }
      }
    }
  }
#endif
