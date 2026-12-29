#if DEBUG && targetEnvironment(simulator)
  import SwiftUI

  /// Use a fresh simulator. No account, provider credentials or cloud request is needed.
  @MainActor
  struct FilesLocationFixture: View {
    static var enabled: Bool {
      let flags = ProcessInfo.processInfo.arguments
      return flags.contains("--ui-testing") && flags.contains("--ui-files-location")
    }

    @State private var running = false
    @State private var message = "Ready"
    @State private var owned: UUID?
    @State private var job: Task<Void, Never>?
    @Environment(\.scenePhase) private var phase

    var body: some View {
      Form {
        Section("Raiun Copies") {
          Text(verbatim: message)
          Button(owned == nil ? "Publish sample files" : "Remove sample files") {
            guard Self.enabled, !running, phase == .active else { return }
            running = true
            job = Task {
              defer { running = false }
              do {
                if let owned {
                  try await FilesLocationController.remove(owned)
                  self.owned = nil
                  message = "Sample location removed"
                } else {
                  let id = try await FilesLocationController.publishFixture()
                  owned = id
                  message = "Registered. Verify Demo.txt, Guide.md and Empty.txt in Files."
                }
              } catch {
                message = "Request failed. Check provisioning and existing domains."
              }
            }
          }
          .disabled(running || phase != .active)
        }
      }
      .onChange(of: phase) { _, state in if state != .active { job?.cancel() } }
      .onDisappear { job?.cancel() }
    }
  }
#endif
