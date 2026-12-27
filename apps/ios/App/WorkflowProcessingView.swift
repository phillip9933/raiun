import RaiunCore
import SwiftUI

struct WorkflowProcessingEntry: View {
  let access: WorkflowFolderAccess
  let inbox: WorkflowFolderBinding?
  let documents: WorkflowFolderBinding?

  @EnvironmentObject private var store: AppStore
  @State private var review: Review?
  @State private var unavailable = false

  private struct Review: Identifiable {
    let id = UUID()
    let session: WorkflowProcessingSession
  }

  var body: some View {
    if access.context.account.oauth == nil {
      Text(
        "Sign in through your OpenCloud provider to use processing. App passwords are not supported."
      )
      .font(.subheadline).foregroundStyle(.secondary)
    } else if let inbox {
      Button("Processing & review", systemImage: "doc.text.magnifyingglass") {
        unavailable = false
        guard let session = try? store.workflowProcessingSession(access: access),
          session.inbox.id == inbox.id, session.documents?.id == documents?.id
        else {
          unavailable = true
          return
        }
        review = Review(session: session)
      }
      .sheet(item: $review) { sheet in
        WorkflowProcessingView(session: sheet.session, account: access.account)
      }
      if unavailable {
        Text(
          "The saved folders do not match Workflow. Check the selected Space and folder settings."
        )
        .font(.subheadline).foregroundStyle(.secondary)
      }
    } else {
      Text("Choose your Workflow Inbox above to check processing and review documents.")
        .font(.subheadline).foregroundStyle(.secondary)
    }
  }
}

private struct WorkflowProcessingView: View {
  let session: WorkflowProcessingSession
  let account: CloudAccount

  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @State private var page: Page = .welcome
  @State private var request: Request?
  @State private var revision = UUID()

  private enum Page {
    case welcome
    case queue(WorkflowProcessingStatus)
    case review(WorkflowProcessingJob)
    case approved(String, WorkflowProcessingApproval)
    case receipt(LocalizedStringKey, String?)
    case problem(LocalizedStringKey, WorkflowProcessingApproval?)
  }

  private struct Request: Identifiable {
    enum Action {
      case status
      case detail(String)
      case confirmed(WorkflowDecision)
      case verify(WorkflowProcessingApproval)
    }
    let id = UUID()
    let action: Action

    var isWrite: Bool {
      switch action {
      case .status, .detail: false
      case .confirmed, .verify: true
      }
    }
    var verification: WorkflowProcessingApproval? {
      switch action {
      case .confirmed(.file(_, let approval)), .verify(let approval): approval
      default: nil
      }
    }
  }

  private var documents: String? {
    session.documents.map { $0.space.destinationLabel(for: $0.folder) }
  }

  var body: some View {
    let screen = revision
    let pending = request
    NavigationStack {
      List {
        if phase == .active {
          if let request {
            if request.isWrite {
              ProgressView(
                "Waiting for the server. If you leave now, check the outcome before trying again.")
            } else {
              ProgressView("Checking Document Workflow…")
            }
          } else {
            content { start($0, from: screen) }
          }
        }
      }
      .id(screen)
      .navigationTitle("Processing & review")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { close() }
        }
        if request == nil {
          ToolbarItem(placement: .primaryAction) {
            switch page {
            case .review, .approved:
              Button("Back to processing", systemImage: "list.bullet") {
                start(.status, from: screen)
              }
              .labelStyle(.iconOnly)
            case .queue:
              Button("Refresh status", systemImage: "arrow.clockwise") {
                start(.status, from: screen)
              }
              .labelStyle(.iconOnly)
            default: EmptyView()
            }
          }
        }
      }
    }
    .privacySensitive()
    .task(id: pending?.id) {
      if let pending, !Task.isCancelled { await run(pending) }
    }
    .onChange(of: phase) { _, value in
      if value != .active { close() }
    }
    .onDisappear { session.invalidate() }
  }

  private func close() {
    session.invalidate()
    request = nil
    page = .welcome
    dismiss()
  }

  @ViewBuilder
  private func content(_ send: @escaping (Request.Action) -> Void) -> some View {
    switch page {
    case .welcome:
      Section {
        WorkflowField("Account", account.displayName)
        WorkflowField("Server", account.server.absoluteString)
        WorkflowField("Inbox", session.inbox.space.destinationLabel(for: session.inbox.folder))
        if let documents { WorkflowField("Documents", documents) }
      }
      Section {
        Text(
          "Connecting uses your OpenCloud sign-in for Document Workflow and selects this Space on the server. Existing processing and backup rules may resume, including any cloud services you enabled."
        )
        Button("Connect", systemImage: "arrow.right.circle") { send(.status) }
      }
    case .queue(let status):
      WorkflowProcessingQueue(status: status, inbox: session.inbox, hasDocuments: documents != nil)
      { send(.detail($0)) }
    case .review(let job):
      WorkflowProcessingReview(job: job, documents: documents) {
        send(.confirmed($0))
      } verify: {
        send(.verify($0))
      }
    case .approved(let source, let approval):
      WorkflowField("Source document", source)
      WorkflowApprovedPlan(source: source, approval: approval) {
        send(.confirmed($0))
      } verify: {
        send(.verify($0))
      }
    case .receipt(let result, let target):
      Label(result, systemImage: "checkmark.circle")
      if let target { WorkflowField("Filing destination", target) }
      Button("Back to processing") { send(.status) }
    case .problem(let message, let verification):
      Label(message, systemImage: "exclamationmark.triangle")
      if let verification {
        WorkflowField("Filing destination", verification.target)
        Button("Verify outcome", systemImage: "checkmark.shield") { send(.verify(verification)) }
      }
      Button("Refresh status") { send(.status) }
    }
  }

  private func start(_ action: Request.Action, from screen: UUID) {
    guard request == nil, screen == revision else { return }
    guard phase == .active, session.isCurrent else {
      close()
      return
    }
    revision = UUID()
    request = Request(action: action)
  }

  private func run(_ task: Request) async {
    guard phase == .active, session.isCurrent, task.id == request?.id else {
      close()
      return
    }
    let next: Page
    do {
      next = try await process(task.action)
    } catch {
      next = failure(error, request: task)
    }
    guard task.id == request?.id, !Task.isCancelled else { return }
    guard phase == .active, session.isCurrent else {
      close()
      return
    }
    revision = UUID()
    page = next
    request = nil
  }

  private func process(_ action: Request.Action) async throws -> Page {
    switch action {
    case .status: return .queue(try await session.status())
    case .detail(let id): return .review(try await session.detail(id))
    case .confirmed(.approve(let job, let name)):
      return .approved(job.path, try await session.approve(job, filename: name))
    case .confirmed(.reject(let job)):
      try await session.reject(job)
      return .receipt("Rejected. The file stays in the Inbox.", nil)
    case .confirmed(.file(_, let plan)): return result(try await session.apply(plan), plan: plan)
    case .verify(let plan): return result(try await session.reconcile(plan), plan: plan)
    }
  }

  private func result(_ outcome: WorkflowProcessingOutcome, plan: WorkflowProcessingApproval)
    -> Page
  {
    if outcome.filed { return .receipt("Filed", outcome.target) }
    if outcome.state == "approved" && !outcome.uncertain {
      return .receipt(
        "Workflow still shows this plan as approved. Check the Inbox and Documents before reopening it.",
        plan.target)
    }
    return .problem("Filing needs verification", plan)
  }

  private func failure(_ error: Error, request: Request) -> Page {
    switch error as? WorkflowProcessingError {
    case .configurationMismatch:
      return .problem(
        "The saved folders do not match Workflow. Check the selected Space and folder settings.",
        nil)
    case .invalidFilename:
      return .problem(
        "Enter a single file name ending in .pdf without folders or special characters.", nil)
    case .staleReview:
      return .problem(
        "This review is no longer current. Refresh and check the document again.", nil)
    case .outcomeUncertain:
      return .problem(
        "The server may have received your decision. Check the outcome in Workflow before trying again.",
        request.verification)
    default:
      return .problem(
        "Couldn’t reach or verify Document Workflow. Check the connection and refresh.", nil)
    }
  }
}
