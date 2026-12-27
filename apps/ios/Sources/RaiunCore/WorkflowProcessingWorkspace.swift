import Foundation

public struct WorkflowProcessingWorkspace: Sendable {
  let connection: WorkflowProcessingConnection
  let statusResponse: WorkflowProcessingStatusResponse
  let intakeResponse: WorkflowProcessingIntakeResponse
  let policy: [String: String]?
  let canFile: Bool
  let verifyDuplicate: (@Sendable (String) async throws -> Void)?

  var client: WorkflowProcessingClient { connection.client }

  public func status(
    verifyParent: @Sendable (String) async throws -> Void
  ) async throws -> WorkflowProcessingStatus {
    try await client.requireCurrent()
    let jobs = statusResponse.jobs.filter { sourceIsInInbox($0.source, space: $0.workflowSpace) }
    let intake = intakeResponse.queue.filter { pathIsInInbox($0.path) }
    guard Set(jobs.map(\.id)).count == jobs.count, Set(intake.map(\.id)).count == intake.count,
      jobs.allSatisfy({
        workflowSafeText($0.id, limit: 128) && workflowSafeText($0.state, limit: 64)
      }),
      intake.allSatisfy({
        workflowSafeText($0.id, limit: 128) && workflowSafeText($0.state, limit: 64)
          && ($0.job.map { workflowSafeText($0, limit: 128) } ?? true)
      })
    else { throw WorkflowProcessingError.invalidResponse }
    var admission = WorkflowProcessingPathAdmission(inbox: client.inboxPath)
    var ordinaryPaths = Set<String>()
    var seen = Set<String>()
    for path in jobs.map(\.source.path) + intake.map(\.path) where seen.insert(path).inserted {
      if try await admission.admits(
        path, verifyParent: verifyParent, requireCurrent: client.requireCurrent)
      {
        ordinaryPaths.insert(path)
      }
    }
    let visibleJobs = jobs.filter { ordinaryPaths.contains($0.source.path) }
    let byID = Dictionary(uniqueKeysWithValues: visibleJobs.map { ($0.id, $0.source) })
    let queue = intake.filter { ordinaryPaths.contains($0.path) }.map { row in
      let matched = row.job.flatMap { id -> String? in
        guard let source = byID[id], let resource = row.resource, let etag = row.etag,
          workflowExact(row.path, source.path), workflowExact(resource, source.resourceId),
          workflowExact(etag, source.etag)
        else { return nil }
        return id
      }
      return WorkflowProcessingIntake(
        id: row.id, path: row.path, state: row.state, jobID: matched,
        decision: row.decision.flatMap(Self.statusToken),
        automaticState: row.automation.flatMap { Self.statusToken($0.state) })
    }
    try await client.requireCurrent()
    return WorkflowProcessingStatus(
      intakeEnabled: intakeResponse.configuration.enabled, intakePaused: intakeResponse.paused,
      intakeHealth: intakeResponse.health.state,
      jobs: visibleJobs.map(\.summary), intake: queue, canFile: canFile,
      hasMore: statusResponse.jobsHasMore || intakeResponse.nextCursor != nil || admission.hasMore)
  }

  public func detail(_ id: String) async throws -> WorkflowProcessingJob {
    guard workflowSafeText(id, limit: 128) else { throw WorkflowProcessingError.invalidResponse }
    let response = try await client.post(
      .job, authorization: connection.authorization, body: ["id": id], limit: 16 * 1_024 * 1_024)
    let envelope = try client.decode(WorkflowProcessingJobEnvelope.self, response)
    let record = envelope.job
    guard workflowExact(record.id, id), sourceIsInInbox(record.source, space: record.workflowSpace)
    else { throw WorkflowProcessingError.configurationMismatch }
    return try await detail(record, data: response)
  }

  public func reject(
    _ shown: WorkflowProcessingJob,
    verifySource: @Sendable (WorkflowProcessingJob) async throws -> Void
  ) async throws {
    let current = try await freshReview(shown)
    guard current.canReject else { throw WorkflowProcessingError.staleReview }
    try await verifySource(current)
    let reply = try await connection.post(
      .reject, ["id": current.id], as: MutationResult.self, limit: 16 * 1_024)
    guard reply.state == "rejected" else { throw WorkflowProcessingError.outcomeUncertain }
  }

  public func approve(
    _ shown: WorkflowProcessingJob, filename: String,
    verifyPlacement: @Sendable (WorkflowProcessingJob, String) async throws -> Void
  ) async throws -> WorkflowProcessingApproval {
    let current = try await freshReview(shown)
    guard current.canApprove, let bundle = current.bundle, let folder = client.documentsPath,
      let policy
    else {
      throw WorkflowProcessingError.staleReview
    }
    let target = try folder.destination(filename).value
    guard !workflowExact(target, current.path),
      policy["rename"] != "off"
        || workflowExact(filename, current.path.components(separatedBy: "/").last ?? "")
    else { throw WorkflowProcessingError.invalidFilename }
    let digest = try WorkflowReviewDigest.digest(bundle: bundle, target: target, policy: policy)
    try await verifyPlacement(current, target)
    let reply = try await connection.post(
      .approve,
      [
        "id": current.id, "policy": policy, "reviewDigest": digest,
        "manualActions": WorkflowReviewDigest.actions(target: target),
      ], as: MutationResult.self, limit: 16 * 1_024)
    guard reply.state == "approved" else { throw WorkflowProcessingError.outcomeUncertain }
    // The POST returns only a status token. Pin the saved manual approval before offering Apply.
    do {
      let recorded = try await detail(current.id)
      guard let approval = recorded.approval, approval.canApply,
        approval.source.matches(current.source), workflowExact(approval.target, target),
        workflowExact(approval.digest, digest)
      else { throw WorkflowProcessingError.outcomeUncertain }
      return approval
    } catch {
      throw WorkflowProcessingError.outcomeUncertain
    }
  }

  public func apply(
    _ approved: WorkflowProcessingApproval,
    verifyPlacement: @Sendable (WorkflowProcessingJob, String) async throws -> Void,
    verifyFiled: @Sendable (WorkflowProcessingApproval) async throws -> Void
  ) async throws -> WorkflowProcessingOutcome {
    try await file(
      approved, operation: .apply, verifyPlacement: verifyPlacement, verifyFiled: verifyFiled)
  }

  public func reconcile(
    _ approved: WorkflowProcessingApproval,
    verifyFiled: @Sendable (WorkflowProcessingApproval) async throws -> Void
  ) async throws -> WorkflowProcessingOutcome {
    try await file(
      approved, operation: .reconcile, verifyPlacement: { _, _ in }, verifyFiled: verifyFiled)
  }

  private func file(
    _ approved: WorkflowProcessingApproval, operation: WorkflowProcessingClient.Operation,
    verifyPlacement: @Sendable (WorkflowProcessingJob, String) async throws -> Void,
    verifyFiled: @Sendable (WorkflowProcessingApproval) async throws -> Void
  ) async throws -> WorkflowProcessingOutcome {
    guard approved.sessionID == client.sessionID else { throw WorkflowProcessingError.staleReview }
    let reviewed = try await detail(approved.jobID)
    guard let pinned = reviewed.approval, approved.matches(pinned),
      operation == .reconcile ? pinned.canReconcile : approved.canApply && pinned.canApply
    else {
      throw WorkflowProcessingError.staleReview
    }
    if operation == .apply { try await verifyPlacement(reviewed, pinned.target) }
    let reply = try await connection.post(
      operation, ["id": approved.jobID], as: MutationResult.self, limit: 64 * 1_024)
    guard let target = reply.target, workflowExact(target, pinned.target),
      ["approved", "folders_pending", "move_intent", "move_done", "tags_intent", "done"].contains(
        reply.state)
    else { throw WorkflowProcessingError.outcomeUncertain }
    if reply.state == "done" {
      try await confirmFiling(reply, pinned: pinned, verifyFiled: verifyFiled)
    }
    return WorkflowProcessingOutcome(
      state: reply.state, target: target, uncertain: reply.state != "done")
  }

  private func confirmFiling(
    _ reply: MutationResult, pinned: WorkflowProcessingApproval,
    verifyFiled: @Sendable (WorkflowProcessingApproval) async throws -> Void
  ) async throws {
    guard reply.uncertain != true else { throw WorkflowProcessingError.outcomeUncertain }
    // v1 can report a successful move without a separate receipt. Check any emitted receipt,
    // then require the pinned completed job and fresh DAV identity/absence either way.
    if let verified = reply.verification {
      guard workflowExact(verified.resourceId, pinned.source.resourceId),
        workflowExact(verified.sha256, pinned.source.sha256), verified.originalResourceId == nil
      else { throw WorkflowProcessingError.outcomeUncertain }
    }
    do {
      let recorded = try await detail(pinned.jobID)
      guard recorded.decision == "done", let approval = recorded.approval, pinned.matches(approval)
      else {
        throw WorkflowProcessingError.outcomeUncertain
      }
      try await verifyFiled(approval)
    } catch {
      throw WorkflowProcessingError.outcomeUncertain
    }
  }

  private func freshReview(_ shown: WorkflowProcessingJob) async throws -> WorkflowProcessingJob {
    guard shown.sessionID == client.sessionID else { throw WorkflowProcessingError.staleReview }
    let current = try await detail(shown.id)
    guard current.source.matches(shown.source), current.bundle == shown.bundle,
      current.policy == shown.policy,
      workflowExact(current.state, shown.state), current.decision == shown.decision,
      current.automaticState == shown.automaticState,
      current.duplicateCheck == shown.duplicateCheck,
      current.potentialDuplicates.map({ Data($0.utf8) })
        == shown.potentialDuplicates.map({ Data($0.utf8) })
    else { throw WorkflowProcessingError.staleReview }
    return current
  }

  private static func statusToken(_ value: String) -> String? {
    workflowSafeText(value, limit: 64) ? value : nil
  }

  func pathIsInInbox(_ value: String) -> Bool {
    guard let path = try? WorkflowProcessingPath(value) else { return false }
    return client.inboxPath.contains(path, direct: !intakeResponse.configuration.recursive)
  }

  private func sourceIsInInbox(_ source: WorkflowProcessingSource, space: String) -> Bool {
    workflowExact(source.server, client.origin)
      && workflowExact(source.account, connection.accountID)
      && workflowExact(source.space, client.spaceID) && workflowExact(space, client.spaceID)
      && workflowSafeText(source.resourceId, limit: 400)
      && workflowSafeText(source.etag, limit: 300)
      && source.sha256.utf8.count == 64
      && source.sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
      && pathIsInInbox(source.path)
  }

  private struct MutationResult: Decodable {
    struct Verification: Decodable {
      let resourceId: String
      let sha256: String
      let originalResourceId: String?
    }

    let state: String
    let target: String?
    let uncertain: Bool?
    let verification: Verification?
  }
}
