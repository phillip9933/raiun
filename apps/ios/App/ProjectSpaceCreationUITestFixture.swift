#if DEBUG
  import Foundation
  import RaiunCore
  import SwiftUI

  // DEV-LIMIT(IOS-023): A paired, synthetic sheet route; no production admission changes.
  @MainActor
  struct ProjectSpaceCreationUITestFixture: View {
    static var enabled: Bool {
      let arguments = ProcessInfo.processInfo.arguments
      return arguments.contains("--ui-testing")
        && arguments.contains("--ui-project-space-sheet-test")
    }

    private let context = AccountSearchContext(
      account: UITestFiles.account, generation: UUID())
    @State private var presented = false
    @State private var submissions: [String] = []
    @State private var cancelled = false

    var body: some View {
      VStack {
        Text("Synthetic Space creation sheet")
        Text(String(submissions.count))
          .accessibilityIdentifier("project-space-fixture.count")
        if let name = submissions.last {
          Text(verbatim: name)
            .accessibilityIdentifier("project-space-fixture.name")
        }
        if cancelled {
          Text("Cancelled").accessibilityIdentifier("project-space-fixture.cancelled")
        }
        Button("Open synthetic sheet") { presented = true }
          .accessibilityIdentifier("project-space-fixture.open")
      }
      .sheet(isPresented: $presented) {
        ProjectSpaceCreationSheet(
          context: context, state: .ready, windowIsCurrent: true,
          isCurrent: { $0.id == context.id },
          reviewedName: { try? ProjectSpaceCreationClient.normalizedName($0) },
          onCreate: {
            submissions.append($0)
            presented = false
          },
          onVerify: { _ in }, onClearWarning: { _ in },
          onClose: { reason in
            if case .cancelled = reason { cancelled = true }
            presented = false
          }
        )
      }
    }
  }
#endif
