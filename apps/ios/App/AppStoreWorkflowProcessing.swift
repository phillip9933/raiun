import Foundation
import RaiunCore

extension AppStore {
  func workflowProcessingSession(access: WorkflowFolderAccess) throws -> WorkflowProcessingSession {
    guard workflowFolderAccessIsCurrent(access), access.context.account.oauth != nil else {
      throw WorkflowProcessingError.unavailable
    }
    let bindings = try workflowFolderBindings(access)
    guard let inbox = bindings[.inbox] else { throw WorkflowProcessingError.unavailable }
    return WorkflowProcessingSession(
      store: self, access: access, inbox: inbox, documents: bindings[.documents])
  }
}

/// A processing sheet owns one foreground session. Nothing from the companion is persisted.
@MainActor
final class WorkflowProcessingSession {
  let inbox: WorkflowFolderBinding
  let documents: WorkflowFolderBinding?

  private weak var store: AppStore?
  private let id = UUID()
  private let access: WorkflowFolderAccess
  private var opened = true
  private var cancelOperation: (() -> Void)?
  private var companionInstance: String?
  private var graphAccount: String?
  private var uncertainJobs: Set<String> = []

  fileprivate init(
    store: AppStore, access: WorkflowFolderAccess,
    inbox: WorkflowFolderBinding, documents: WorkflowFolderBinding?
  ) {
    self.store = store
    self.access = access
    self.inbox = inbox
    self.documents = documents
  }

  var isCurrent: Bool {
    guard opened, let store, store.workflowFolderAccessIsCurrent(access),
      let bindings = try? store.workflowFolderBindings(access)
    else { return false }
    return bindings[.inbox]?.id == inbox.id && bindings[.documents]?.id == documents?.id
  }

  func invalidate() {
    opened = false
    cancelOperation?()
    companionInstance = nil
    graphAccount = nil
    uncertainJobs.removeAll()
  }

  func status() async throws -> WorkflowProcessingStatus {
    try await run { try await $0.status() }
  }

  func detail(_ id: String) async throws -> WorkflowProcessingJob {
    let job = try await run { verified in
      let job = try await verified.workspace.detail(id)
      try await verified.verifyDisplay(job)
      return job
    }
    uncertainJobs.remove(job.id)
    return job
  }

  func reject(_ job: WorkflowProcessingJob) async throws {
    try await run(mutationJob: job.id) { verified in
      try await verified.workspace.reject(job, verifySource: verified.verifySource)
    }
  }

  func approve(_ job: WorkflowProcessingJob, filename: String) async throws
    -> WorkflowProcessingApproval
  {
    try await run(mutationJob: job.id) {
      try await $0.workspace.approve(job, filename: filename, verifyPlacement: $0.verifyPlacement)
    }
  }

  func apply(_ approval: WorkflowProcessingApproval) async throws -> WorkflowProcessingOutcome {
    let result = try await run(mutationJob: approval.jobID) {
      try await $0.workspace.apply(
        approval, verifyPlacement: $0.verifyPlacement, verifyFiled: $0.verifyFiled)
    }
    if result.filed {
      uncertainJobs.remove(approval.jobID)
    } else {
      uncertainJobs.insert(approval.jobID)
    }
    return result
  }

  func reconcile(_ approval: WorkflowProcessingApproval) async throws -> WorkflowProcessingOutcome {
    let result = try await run(mutationJob: approval.jobID, explicitReconciliation: true) {
      try await $0.workspace.reconcile(approval, verifyFiled: $0.verifyFiled)
    }
    if result.filed {
      uncertainJobs.remove(approval.jobID)
    } else {
      uncertainJobs.insert(approval.jobID)
    }
    return result
  }

  private func requireCurrent() throws {
    try Task.checkCancellation()
    guard isCurrent else { throw CancellationError() }
  }

  private struct Verified: Sendable {
    let workspace: WorkflowProcessingWorkspace
    let inbox: WorkflowFolderBinding
    let source: OpenCloudClient
    let documents: WorkflowFolderBinding?
    let destination: OpenCloudClient?
    let credential: AccessCredential
    let requireCurrent: @Sendable () async throws -> Void

    func status() async throws -> WorkflowProcessingStatus {
      try await workspace.status { path in
        try await source.verifyWorkflowProcessingNestedParent(
          path, inbox: inbox, credential: credential, requireCurrent: requireCurrent)
      }
    }

    func verifySource(_ job: WorkflowProcessingJob) async throws {
      try await source.verifyWorkflowProcessingSource(
        job, inbox: inbox, credential: credential, requireCurrent: requireCurrent)
    }

    func verifyPlacement(_ job: WorkflowProcessingJob, target: String) async throws {
      guard let documents, let destination else {
        throw WorkflowProcessingError.configurationMismatch
      }
      try await verifySource(job)
      try await destination.verifyWorkflowProcessingTargetAbsent(
        target, documents: documents, credential: credential, requireCurrent: requireCurrent)
    }

    func verifyDisplay(_ job: WorkflowProcessingJob) async throws {
      do {
        try await verifySource(job)
      } catch CloudError.http(404) {
        // The journal may still refer to Inbox after a move. Only the pinned ordinary
        // Documents item can authorize review of that job from its new location.
        guard let approval = job.approval, !approval.canApply else {
          throw WorkflowProcessingError.staleReview
        }
        try await verifyFiled(approval)
      }
    }

    func verifyFiled(_ approval: WorkflowProcessingApproval) async throws {
      guard let documents, let destination else {
        throw WorkflowProcessingError.configurationMismatch
      }
      try await destination.verifyWorkflowProcessingFilingDestination(
        approval, documents: documents, credential: credential, requireCurrent: requireCurrent)
      try await source.verifyWorkflowProcessingFilingSourceAbsent(
        approval, inbox: inbox, credential: credential, requireCurrent: requireCurrent)
    }
  }

  private func run<Value: Sendable>(
    mutationJob: String? = nil, explicitReconciliation: Bool = false,
    _ operation: @escaping @Sendable (Verified) async throws -> Value
  ) async throws -> Value {
    try requireCurrent()
    guard let store else { throw CancellationError() }
    guard cancelOperation == nil else { throw WorkflowProcessingError.operationInProgress }
    if let mutationJob, uncertainJobs.contains(mutationJob), !explicitReconciliation {
      throw WorkflowProcessingError.outcomeUncertain
    }
    let tracked: @Sendable () async throws -> Value = {
      let verified = try await self.verifiedWorkspace()
      return try await operation(verified)
    }
    let task = Task {
      if mutationJob != nil {
        return try await store.networkMutation(tracked) { _ in
          WorkflowProcessingError.outcomeUncertain
        }
      }
      return try await store.network(tracked)
    }
    cancelOperation = { task.cancel() }
    defer { cancelOperation = nil }
    let result: Value
    do {
      result = try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        task.cancel()
      }
    } catch WorkflowProcessingError.outcomeUncertain {
      if let mutationJob { uncertainJobs.insert(mutationJob) }
      throw WorkflowProcessingError.outcomeUncertain
    }
    do {
      try requireCurrent()
      return result
    } catch {
      if let mutationJob {
        uncertainJobs.insert(mutationJob)
        throw WorkflowProcessingError.outcomeUncertain
      }
      throw error
    }
  }

  private func verifiedWorkspace() async throws -> Verified {
    try requireCurrent()
    guard let store else { throw CancellationError() }
    let current: @MainActor @Sendable () throws -> Void = { [weak self] in
      guard let self else { throw CancellationError() }
      try self.requireCurrent()
    }
    let client = try WorkflowProcessingClient(
      inbox: inbox, documents: documents, account: access.account, sessionID: id,
      disallowsCellular: store.browsingDisallowsCellular,
      requireCurrent: { try await current() })

    // Establish the reader's public identity before loading or passing a bearer credential.
    let discovery = try await client.discovery()
    try current()
    if let previous = companionInstance, !previous.utf8.elementsEqual(discovery.instance.utf8) {
      invalidate()
      throw WorkflowProcessingError.configurationMismatch
    }
    let credential = try await store.credential(access.context.account)
    try current()
    let connection = try await client.authenticate(credential, after: discovery)
    try current()
    if let previous = graphAccount, !previous.utf8.elementsEqual(connection.accountID.utf8) {
      invalidate()
      throw WorkflowProcessingError.configurationMismatch
    }

    let admission = try store.appLock.captureAdmission()
    let routes = store.browsingTransport(
      access.context.account, admission: admission, requireCurrent: current)
    let inbox = inbox
    let files = OpenCloudClient(
      account: access.account, transport: routes.forFolderReads(at: inbox.folder))
    _ = try await files.verifyWorkflowFolder(
      inbox, credential: credential, requireCurrent: { try await current() })
    let destination = documents.map { documents in
      OpenCloudClient(
        account: access.account, transport: routes.forFolderReads(at: documents.folder))
    }
    if let documents, let destination {
      _ = try await destination.verifyWorkflowFolder(
        documents, credential: credential, requireCurrent: { try await current() })
    }
    try current()
    let workspace = try await connection.workspace { path in
      try await files.verifyWorkflowProcessingDuplicate(
        path, inbox: inbox, credential: credential, requireCurrent: { try await current() })
    }
    try current()
    companionInstance = discovery.instance
    graphAccount = connection.accountID
    return Verified(
      workspace: workspace, inbox: inbox, source: files, documents: documents,
      destination: destination,
      credential: credential, requireCurrent: { try await current() })
  }
}
