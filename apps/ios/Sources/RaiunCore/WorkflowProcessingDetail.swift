import Foundation

struct WorkflowProcessingJobEnvelope: Decodable {
  let job: WorkflowProcessingJobResponse
}

struct WorkflowProcessingJobResponse: Decodable, Sendable {
  struct Automation: Decodable, Sendable { let state: String }
  struct Duplicate: Decodable, Sendable { let path: String }

  let id: String
  let state: String
  let decision: String?
  let workflowSpace: String
  let source: WorkflowProcessingSource
  let automation: Automation?
  let potentialDuplicates: [Duplicate]?
  let duplicateCheck: String?

  var summary: WorkflowProcessingSummary {
    WorkflowProcessingSummary(
      id: id, path: source.path, state: state, decision: decision, automaticState: automation?.state
    )
  }
}

extension WorkflowProcessingWorkspace {
  func detail(_ record: WorkflowProcessingJobResponse, data: Data) async throws
    -> WorkflowProcessingJob
  {
    guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let wire = envelope["job"] as? [String: Any], workflowSafeText(record.state, limit: 64),
      [record.decision, record.automation?.state].compactMap({ $0 }).allSatisfy({
        workflowSafeText($0, limit: 64)
      })
    else { throw WorkflowProcessingError.invalidResponse }
    let rawBundle = wire["bundle"] as? [String: Any]
    var bundle: Data?
    var pages: [String] = []
    var claims: [WorkflowProcessingClaim] = []
    var legalBundle = false
    if let rawBundle {
      let checked = try parseBundle(rawBundle, source: record.source)
      bundle = checked.canonical
      // A source journal entry can retain a distinct remote filing Space; do not present its evidence.
      if checked.sameSpace, !Self.isCrossSpaceApproval(wire["approval"]) {
        pages = checked.pages
        claims = checked.claims
        legalBundle = checked.applicable
      }
    } else if wire["bundle"] != nil && !(wire["bundle"] is NSNull) {
      throw WorkflowProcessingError.invalidResponse
    }
    let duplicatePaths = try await duplicates(record)
    // Existing approvals with a different policy/destination can be inspected, never used for filing.
    let approval =
      if canFile, legalBundle, let bundle, let rawApproval = wire["approval"] as? [String: Any] {
        try checkedApproval(rawApproval, record: record, bundle: bundle)
      } else {
        nil as WorkflowProcessingApproval?
      }
    let underReview = ["needs_review", "needs_details"].contains(record.state)
    let activeAutomation =
      record.automation.map { ["pending", "running"].contains($0.state) } ?? false
    let canReject =
      policy != nil && record.decision == nil && underReview && !activeAutomation && legalBundle
    return WorkflowProcessingJob(
      summary: record.summary, claims: claims, pages: pages, potentialDuplicates: duplicatePaths,
      duplicateCheck: duplicatePaths.count == record.potentialDuplicates?.count
        ? record.duplicateCheck ?? "unavailable" : "unavailable", canReject: canReject,
      canApprove: canFile && canReject && record.source.path.lowercased().hasSuffix(".pdf"),
      canRename: policy.map { $0["rename"] != "off" } ?? false,
      approval: approval, source: record.source, bundle: bundle, policy: policy,
      sessionID: client.sessionID)
  }

  private func parseBundle(
    _ raw: [String: Any], source: WorkflowProcessingSource
  ) throws -> (
    canonical: Data, pages: [String], claims: [WorkflowProcessingClaim], sameSpace: Bool,
    applicable: Bool
  ) {
    let data = try WorkflowReviewDigest.canonical(raw)
    let bundle = try client.decode(Bundle.self, data)
    guard bundle.schemaVersion == 1, bundle.source.matches(source),
      bundle.pages.count <= 10_000,
      bundle.pages.reduce(0, { $0 + $1.utf16.count }) <= 8_000_000
    else { throw WorkflowProcessingError.invalidResponse }
    let sameSpace = bundle.destinationSpace.map { workflowExact($0, client.spaceID) } ?? true
    let hasProposal = bundle.proposal != nil
    let manual = bundle.manualReview.map {
      ["evidence", "date", "capacity", "text", "rules"].contains($0.reason)
    }
    let applicable =
      sameSpace && !bundle.pages.isEmpty
      && (hasProposal || manual == true)
    let claims = try bundle.proposal?.check(pages: bundle.pages) ?? []
    return (data, bundle.pages, claims, sameSpace, applicable)
  }

  private func duplicates(_ record: WorkflowProcessingJobResponse) async throws -> [String] {
    guard let rows = record.potentialDuplicates, rows.count <= 3,
      let check = record.duplicateCheck, ["complete", "unavailable"].contains(check)
    else { throw WorkflowProcessingError.invalidResponse }
    guard let verifyDuplicate else { return [] }
    var scoped = Set<String>()
    for path in Set(rows.map(\.path)).sorted() where pathIsInInbox(path) {
      if try await workflowOrdinaryPath(
        path, verify: verifyDuplicate, requireCurrent: client.requireCurrent)
      {
        scoped.insert(path)
      }
    }
    return scoped.sorted()
  }

  private func checkedApproval(
    _ raw: [String: Any], record: WorkflowProcessingJobResponse, bundle: Data
  ) throws -> WorkflowProcessingApproval? {
    guard
      Set(raw.keys) == [
        "schemaVersion", "decision", "source", "manualActions", "reviewDigest", "policy", "actions",
        "reviewedAt",
      ], let actions = raw["actions"] as? [String: Any],
      Set(actions.keys) == ["target", "addTags"],
      let manual = raw["manualActions"] as? [String: Any],
      Set(manual.keys) == ["target", "addTags"],
      let approval = try? client.decode(Approval.self, WorkflowReviewDigest.canonical(raw)),
      let decision = record.decision, let folder = client.documentsPath,
      ["approved", "folders_pending", "move_intent", "move_done", "tags_intent", "done"].contains(
        decision),
      approval.schemaVersion == 1, approval.decision == "approve",
      approval.source.matches(record.source), let policy, approval.policy == policy,
      let target = try? WorkflowProcessingPath(approval.actions.target),
      folder.contains(target, direct: true), let filename = target.segments.last,
      (try? folder.destination(filename)) != nil,
      policy["rename"] != "off"
        || workflowExact(filename, record.source.path.components(separatedBy: "/").last ?? ""),
      !workflowExact(target.value, record.source.path),
      workflowExact(target.value, approval.manualActions.target),
      approval.actions.addTags.isEmpty, approval.manualActions.addTags.isEmpty,
      workflowSafeText(approval.reviewedAt, limit: 80),
      workflowExact(
        approval.reviewDigest,
        try WorkflowReviewDigest.digest(bundle: bundle, target: target.value, policy: policy))
    else { return nil }
    return WorkflowProcessingApproval(
      jobID: record.id, target: target.value, canApply: decision == "approved",
      canReconcile: true, sessionID: client.sessionID, source: record.source,
      digest: approval.reviewDigest, reviewedAt: approval.reviewedAt)
  }

  private static func isCrossSpaceApproval(_ value: Any?) -> Bool {
    guard let approval = value as? [String: Any],
      let actions = approval["actions"] as? [String: Any]
    else { return false }
    return actions["targetSpace"] != nil
  }

  private struct Approval: Decodable {
    struct Actions: Decodable {
      let target: String
      let addTags: [String]
    }

    let schemaVersion: Int
    let decision: String
    let source: WorkflowProcessingSource
    let manualActions: Actions
    let reviewDigest: String
    let policy: [String: String]
    let actions: Actions
    let reviewedAt: String
  }

  private struct Bundle: Decodable {
    struct ManualReview: Decodable { let reason: String }

    let schemaVersion: Int
    let source: WorkflowProcessingSource
    let pages: [String]
    let proposal: Proposal?
    let manualReview: ManualReview?
    let destinationSpace: String?
  }

  private struct Proposal: Decodable {
    struct Claim: Decodable {
      let value: String
      let evidence: [WorkflowProcessingEvidence]

      func check(field: String, pages: [String]) throws -> WorkflowProcessingClaim {
        guard (1...150).contains(value.utf16.count), (1...8).contains(evidence.count),
          evidence.allSatisfy({
            $0.page > 0 && $0.page <= pages.count && (1...2_000).contains($0.quote.utf16.count)
              && pages[$0.page - 1].range(of: $0.quote, options: .literal) != nil
          })
        else { throw WorkflowProcessingError.invalidResponse }
        return WorkflowProcessingClaim(field: field, value: value, evidence: evidence)
      }
    }

    let issuer: Claim
    let date: Claim
    let kind: Claim
    let folder: Claim
    let tags: [Claim]

    func check(pages: [String]) throws -> [WorkflowProcessingClaim] {
      guard tags.count <= 50 else { throw WorkflowProcessingError.invalidResponse }
      let fields = [("issuer", issuer), ("date", date), ("kind", kind), ("folder", folder)]
      return try (fields + tags.map { ("tags", $0) }).map {
        try $0.1.check(field: $0.0, pages: pages)
      }
    }
  }
}
