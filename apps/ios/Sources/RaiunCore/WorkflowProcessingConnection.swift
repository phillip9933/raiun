import Foundation

/// An authenticated foreground operation. The caller retains the credential only for this operation.
public struct WorkflowProcessingConnection: Sendable {
  let client: WorkflowProcessingClient
  public let accountID: String
  let authorization: String

  // Every operation checks returned workspace identity and live configuration independently of
  // local folder identity checks. Bound state belongs to this credential and this operation only.
  public func workspace(
    verifyDuplicate: (@Sendable (String) async throws -> Void)? = nil
  ) async throws -> WorkflowProcessingWorkspace {
    let status = try await post(
      .status, ["activeOnly": true], as: WorkflowProcessingStatusResponse.self,
      limit: 2 * 1_024 * 1_024)
    guard status.actor.mode == "live", workflowExact(status.actor.server, client.origin),
      workflowExact(status.actor.account, accountID),
      workflowExact(status.actor.space, client.spaceID), status.jobSummaries,
      status.jobs.count <= 200
    else { throw WorkflowProcessingError.configurationMismatch }
    let intake = try await post(
      .intake, ["currentInbox": true, "includeHistory": false, "limit": 100],
      as: WorkflowProcessingIntakeResponse.self, limit: 2 * 1_024 * 1_024)
    guard intake.configured, workflowExact(intake.configuration.folder, client.inboxPath.value),
      intake.queue.count <= 100, workflowSafeText(intake.health.state, limit: 40)
    else { throw WorkflowProcessingError.configurationMismatch }
    let policy = try status.checkedPolicy()
    let canFile =
      policy?["move"] != nil && policy?["move"] != "off" && client.sameSpace
      && workflowExact(intake.destinationSpace, client.spaceID)
      && client.documentsPath.map {
        workflowExact(intake.destinationRoot, $0.value)
          && !workflowExact($0.value, client.inboxPath.value)
          && !$0.contains(client.inboxPath) && !client.inboxPath.contains($0)
      } == true
    return WorkflowProcessingWorkspace(
      connection: self, statusResponse: status, intakeResponse: intake, policy: policy,
      canFile: canFile, verifyDuplicate: verifyDuplicate)
  }

  func post<Value: Decodable>(
    _ operation: WorkflowProcessingClient.Operation, _ body: [String: Any], as type: Value.Type,
    limit: Int
  ) async throws -> Value {
    let data = try await client.post(
      operation, authorization: authorization, body: body, limit: limit)
    do {
      return try client.decode(type, data)
    } catch {
      if operation.changesState { throw WorkflowProcessingError.outcomeUncertain }
      throw error
    }
  }
}

struct WorkflowProcessingStatusResponse: Decodable, Sendable {
  struct Actor: Decodable, Sendable {
    let server: String
    let account: String
    let space: String
    let mode: String
  }

  struct Preferences: Decodable, Sendable {
    let policy: [String: String]
  }

  let actor: Actor
  let preferences: Preferences?
  let jobs: [WorkflowProcessingJobResponse]
  let jobSummaries: Bool
  let jobsHasMore: Bool

  func checkedPolicy() throws -> [String: String]? {
    guard let policy = preferences?.policy else { return nil }
    let required = Set(["ocr", "rename", "move", "tags", "aiInput", "aiOutput"])
    let keys = Set(policy.keys)
    guard keys == required || keys == required.union(["fields"]),
      policy.values.allSatisfy({ ["off", "suggest", "automatic"].contains($0) })
    else { throw WorkflowProcessingError.invalidResponse }
    return policy
  }
}

struct WorkflowProcessingIntakeResponse: Decodable, Sendable {
  struct Configuration: Decodable, Sendable {
    let folder: String
    let enabled: Bool
    let recursive: Bool
  }

  struct Row: Decodable, Sendable {
    let id: String
    let path: String
    let state: String
    let job: String?
    let resource: String?
    let etag: String?
    let decision: String?
    let automation: WorkflowProcessingJobResponse.Automation?
  }

  struct Health: Decodable, Sendable { let state: String }

  let health: Health
  let configured: Bool
  let configuration: Configuration
  let paused: Bool
  let queue: [Row]
  let nextCursor: String?
  let destinationSpace: String
  let destinationRoot: String
}
