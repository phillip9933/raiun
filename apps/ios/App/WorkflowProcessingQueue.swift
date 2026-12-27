import RaiunCore
import SwiftUI

struct WorkflowField: View {
  let title: LocalizedStringKey
  let value: String

  init(_ title: LocalizedStringKey, _ value: String) {
    self.title = title
    self.value = value
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(.subheadline).foregroundStyle(.secondary)
      Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
  }
}

extension WorkflowProcessingSummary {
  var processingLabel: LocalizedStringKey {
    workflowLabel(state: state, decision: decision, automatic: automaticState)
  }
}

func workflowLabel(state: String, decision: String? = nil, automatic: String? = nil)
  -> LocalizedStringKey
{
  switch decision ?? automatic ?? state {
  case "done": decision == "done" ? "Filed" : "Processed"
  case "approved": "Approved for filing"
  case "rejected": "Rejected. The file stays in the Inbox."
  case "conflict": "Conflict. Review a new filing plan in the web app."
  case "move_intent", "copy_intent", "tags_intent", "move_done", "folders_pending":
    "Filing needs verification"
  case "failed", "held", "error": "Needs attention"
  case "processed": "Processed"
  case "pending", "settling", "queued": "Waiting to process"
  case "running", "processing": "Processing"
  case "needs_review", "prepared": "Ready to review"
  case "needs_ocr": "Needs text extraction"
  case "needs_details": "Needs filing details"
  case "cancelled": "Cancelled"
  case "duplicate": "Possible duplicate"
  case "restored": "Restored copy"
  case "trashed", "removed": "In OpenCloud trash"
  case "unprocessed": "Not processed yet"
  case "superseded": "Replaced by a newer upload"
  default: "Check in the web app"
  }
}

struct WorkflowProcessingQueue: View {
  let status: WorkflowProcessingStatus
  let inbox: WorkflowFolderBinding
  let hasDocuments: Bool
  let open: (String) -> Void

  private var intake: [WorkflowProcessingIntake] {
    let shown = Set(status.jobs.map(\.id))
    return status.intake.filter { !shown.contains($0.jobID ?? "") }
  }

  private var processing: LocalizedStringKey {
    if !status.intakeEnabled { return "Automatic processing is off" }
    if status.intakePaused { return "Automatic processing is paused" }
    if status.intakeHealth == "held" { return "Needs attention" }
    return "Automatic processing is on"
  }

  var body: some View {
    Section("Processing status") {
      WorkflowField("Inbox", inbox.space.destinationLabel(for: inbox.folder))
      Text(processing)
      if !hasDocuments {
        Text(
          "To file documents, choose the Workflow destination as Documents in the same Space as your Inbox."
        )
        .font(.subheadline).foregroundStyle(.secondary)
      } else if !status.canFile {
        Text(
          "Filing is unavailable. Check that Workflow allows moves and that Inbox and Documents match the server settings."
        ).font(.subheadline).foregroundStyle(.secondary)
      }
    }
    if !status.jobs.isEmpty {
      Section("Documents to review") {
        ForEach(status.jobs) { job in
          Button {
            open(job.id)
          } label: {
            HStack {
              row(job.path, job.processingLabel)
              Spacer()
              Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true)
            }
          }
          .accessibilityHint("Review document")
        }
      }
    }
    let rows = intake
    if !rows.isEmpty {
      Section("Inbox activity") {
        ForEach(rows) { entry in
          row(
            entry.path,
            workflowLabel(
              state: entry.state, decision: entry.decision, automatic: entry.automaticState))
        }
      }
    } else if status.jobs.isEmpty {
      Text("No current documents in this Inbox.").foregroundStyle(.secondary)
    }
    Text(
      "Filed documents leave this list. If a move was interrupted, check Documents or the Workflow history in the web app."
    ).font(.footnote).foregroundStyle(.secondary)
    if status.hasMore {
      Text("Showing recent items only. Open Workflow in the browser for the full history.")
        .font(.subheadline).foregroundStyle(.secondary)
    }
  }

  private func row(_ path: String, _ state: LocalizedStringKey) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(verbatim: path).foregroundStyle(.primary)
      Text(state).font(.subheadline).foregroundStyle(.secondary)
    }
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .combine)
  }
}
