import RaiunCore
import SwiftUI

struct WorkflowProcessingReview: View {
  let job: WorkflowProcessingJob
  let documents: String?
  let confirm: (WorkflowDecision) -> Void
  let verify: (WorkflowProcessingApproval) -> Void

  var body: some View {
    Section {
      WorkflowField("Source document", job.path)
      Text(job.summary.processingLabel).font(.subheadline)
      if job.duplicateCheck != "complete" {
        Label(
          "Workflow could not complete the duplicate check.",
          systemImage: "exclamationmark.triangle")
      }
    }
    if !job.potentialDuplicates.isEmpty {
      Section("Possible duplicates") {
        ForEach(job.potentialDuplicates.indices, id: \.self) { index in
          Text(verbatim: job.potentialDuplicates[index])
        }
      }
    }
    Section("Suggested details") {
      if job.claims.isEmpty {
        Text("No suggested details are available.").foregroundStyle(.secondary)
      }
      ForEach(job.claims.indices, id: \.self) { index in
        claim(job.claims[index])
      }
    }
    if !job.pages.isEmpty {
      Section("Extracted text") {
        ForEach(job.pages.indices, id: \.self) { index in
          DisclosureGroup {
            WorkflowTextPage(text: job.pages[index])
          } label: {
            pageNumber(index + 1)
          }
        }
      }
    }
    if let approval = job.approval {
      WorkflowApprovedPlan(source: job.path, approval: approval, confirm: confirm, verify: verify)
    } else {
      WorkflowFilingOptions(job: job, documents: documents, confirm: confirm)
    }
  }

  private func claim(_ item: WorkflowProcessingClaim) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      WorkflowField(fieldName(item.field), item.value)
      if !item.evidence.isEmpty {
        DisclosureGroup("Supporting text") {
          ForEach(item.evidence.indices, id: \.self) { index in
            let evidence = item.evidence[index]
            VStack(alignment: .leading) {
              pageNumber(evidence.page).font(.caption).foregroundStyle(.secondary)
              Text(verbatim: evidence.quote).font(.subheadline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }
    }
  }

  private func pageNumber(_ page: Int) -> some View {
    HStack {
      Text("Page")
      Text(verbatim: String(page))
    }.accessibilityElement(children: .combine)
  }

  private func fieldName(_ field: String) -> LocalizedStringKey {
    switch field {
    case "issuer": "Issuer"
    case "date": "Date"
    case "kind": "Document type"
    case "folder": "Suggested folder"
    case "tag", "tags": "Suggested tag"
    default: "Suggested details"
    }
  }
}

private struct WorkflowTextPage: View {
  let text: String
  @State private var index = 0

  var body: some View {
    let parts = WorkflowDocumentPresentation.sections(of: text)
    if parts.indices.contains(index) {
      Text(verbatim: String(parts[index])).font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
      if parts.count > 1 {
        HStack {
          Button("Previous section", systemImage: "chevron.backward") {
            if index > 0 { index -= 1 }
          }
          .disabled(index == 0)
          Spacer()
          Text(verbatim: "\(index + 1) / \(parts.count)").monospacedDigit()
          Spacer()
          Button("Next section", systemImage: "chevron.forward") {
            if index + 1 < parts.count { index += 1 }
          }
          .disabled(index + 1 >= parts.count)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
      }
    }
  }
}

private struct WorkflowFilingOptions: View {
  let job: WorkflowProcessingJob
  let documents: String?
  let confirm: (WorkflowDecision) -> Void
  @State private var editedName: String?

  var body: some View {
    let original = String(job.path.split(separator: "/").last ?? "")
    let name = job.canRename ? editedName ?? original : original
    let valid = WorkflowDocumentPresentation.isValidFilename(name)
    if job.canApprove, let documents {
      Section("Filing destination") {
        Text(verbatim: documents).fixedSize(horizontal: false, vertical: true)
        if job.canRename {
          TextField(
            "PDF file name",
            text: Binding(get: { name }, set: { editedName = $0 })
          )
          .autocorrectionDisabled().textInputAutocapitalization(.never)
        } else {
          WorkflowField("PDF file name", name)
        }
        if !valid {
          Text("Enter a single file name ending in .pdf without folders or special characters.")
            .font(.subheadline).foregroundStyle(.secondary)
        }
        Text(
          "Check the file name and destination. Filing uses this name directly in Documents. Suggested tags are not added."
        )
        .font(.subheadline).foregroundStyle(.secondary)
        WorkflowDecisionButton(
          decision: .approve(job, name), destination: documents + " / " + name, confirm: confirm
        )
        .disabled(!valid)
      }
    } else if job.decision == nil {
      Text("This document needs the web app for further action.").foregroundStyle(.secondary)
    }
    if job.canReject {
      Section {
        WorkflowDecisionButton(decision: .reject(job), destination: nil, confirm: confirm)
      }
    }
  }
}

struct WorkflowApprovedPlan: View {
  let source: String
  let approval: WorkflowProcessingApproval
  let confirm: (WorkflowDecision) -> Void
  let verify: (WorkflowProcessingApproval) -> Void

  var body: some View {
    Section(
      approval.canApply
        ? LocalizedStringKey("Approved for filing")
        : LocalizedStringKey("Filing needs verification")
    ) {
      WorkflowField("Filing destination", approval.target)
      if approval.canApply {
        WorkflowDecisionButton(
          decision: .file(source, approval), destination: approval.target, confirm: confirm)
      }
      if approval.canReconcile && !approval.canApply {
        Button("Verify outcome", systemImage: "checkmark.shield") { verify(approval) }
      }
      if !approval.canApply && !approval.canReconcile {
        Text("This document needs the web app for further action.").foregroundStyle(.secondary)
      }
    }
  }
}
