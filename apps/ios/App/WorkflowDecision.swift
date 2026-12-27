import RaiunCore
import SwiftUI

enum WorkflowDecision {
  case approve(WorkflowProcessingJob, String)
  case reject(WorkflowProcessingJob)
  case file(String, WorkflowProcessingApproval)

  var source: String {
    switch self {
    case .approve(let job, _), .reject(let job): job.path
    case .file(let source, _): source
    }
  }

  var command: LocalizedStringKey {
    switch self {
    case .approve: "Approve filing"
    case .reject: "Reject"
    case .file: "File document"
    }
  }

  var question: LocalizedStringKey {
    switch self {
    case .approve: "Approve this filing plan?"
    case .reject: "Reject this document?"
    case .file: "Move this document?"
    }
  }

  var explanation: LocalizedStringKey {
    switch self {
    case .approve:
      "Workflow will record your approval. The file will stay in the Inbox until you choose File document."
    case .reject:
      "Workflow will record the rejection and cancel pending automatic filing for this document. The original file stays in place."
    case .file:
      "Workflow will move the original file to the approved destination. Check the name and folder before continuing."
    }
  }

  var icon: String {
    switch self {
    case .approve: "checkmark.circle"
    case .reject: "xmark.circle"
    case .file: "folder"
    }
  }
}

struct WorkflowDecisionButton: View {
  let decision: WorkflowDecision
  let destination: String?
  let confirm: (WorkflowDecision) -> Void

  var body: some View {
    NavigationLink {
      WorkflowConfirmation(decision: decision, destination: destination, confirm: confirm)
    } label: {
      Label(decision.command, systemImage: decision.icon)
    }
  }
}

private struct WorkflowConfirmation: View {
  let decision: WorkflowDecision
  let destination: String?
  let confirm: (WorkflowDecision) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var submitted = false

  private var role: ButtonRole? {
    if case .reject = decision { return .destructive }
    return nil
  }

  var body: some View {
    List {
      Section {
        Text(decision.question).font(.headline)
        Text(decision.explanation)
      }
      Section {
        WorkflowField("Source document", decision.source)
        if let destination { WorkflowField("Filing destination", destination) }
      }
      Section {
        Button(role: role) {
          guard !submitted else { return }
          submitted = true
          dismiss()
          confirm(decision)
        } label: {
          Label(decision.command, systemImage: decision.icon)
        }
        .disabled(submitted)
        Button("Cancel", role: .cancel) { dismiss() }
      }
    }
    .navigationTitle(decision.command)
    .navigationBarTitleDisplayMode(.inline)
    .privacySensitive()
  }
}
