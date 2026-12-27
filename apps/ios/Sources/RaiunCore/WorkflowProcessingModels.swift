import Foundation

public enum WorkflowProcessingError: Error, Equatable, Sendable {
  case unavailable
  case configurationMismatch
  case invalidResponse
  case invalidFilename
  case staleReview
  case operationInProgress
  case outcomeUncertain
}

public struct WorkflowProcessingStatus: Sendable {
  public let intakeEnabled: Bool
  public let intakePaused: Bool
  public let intakeHealth: String
  public let jobs: [WorkflowProcessingSummary]
  public let intake: [WorkflowProcessingIntake]
  public let canFile: Bool
  public let hasMore: Bool
}

public struct WorkflowProcessingSummary: Identifiable, Sendable {
  public let id: String
  public let path: String
  public let state: String
  public let decision: String?
  public let automaticState: String?
}

public struct WorkflowProcessingIntake: Identifiable, Sendable {
  public let id: String
  public let path: String
  public let state: String
  public let jobID: String?
  public let decision: String?
  public let automaticState: String?
}

public struct WorkflowProcessingClaim: Sendable {
  public let field: String
  public let value: String
  public let evidence: [WorkflowProcessingEvidence]
}

public struct WorkflowProcessingEvidence: Decodable, Equatable, Sendable {
  public let page: Int
  public let quote: String
}

public struct WorkflowProcessingJob: Identifiable, Sendable {
  public let summary: WorkflowProcessingSummary
  public let claims: [WorkflowProcessingClaim]
  public let pages: [String]
  public let potentialDuplicates: [String]
  public let duplicateCheck: String
  public let canReject: Bool
  public let canApprove: Bool
  public let canRename: Bool
  public let approval: WorkflowProcessingApproval?

  public var id: String { summary.id }
  public var path: String { summary.path }
  public var state: String { summary.state }
  public var decision: String? { summary.decision }
  public var automaticState: String? { summary.automaticState }

  let source: WorkflowProcessingSource
  let bundle: Data?
  let policy: [String: String]?
  let sessionID: UUID
}

public struct WorkflowProcessingApproval: Sendable {
  public let jobID: String
  public let target: String
  public let canApply: Bool
  public let canReconcile: Bool

  let sessionID: UUID
  let source: WorkflowProcessingSource
  let digest: String
  let reviewedAt: String

  func matches(_ other: Self) -> Bool {
    sessionID == other.sessionID && workflowExact(jobID, other.jobID)
      && source.matches(other.source) && workflowExact(target, other.target)
      && workflowExact(digest, other.digest) && workflowExact(reviewedAt, other.reviewedAt)
  }
}

public struct WorkflowProcessingOutcome: Sendable {
  public let state: String
  public let target: String
  public let uncertain: Bool
  public var filed: Bool { state == "done" && !uncertain }
}

struct WorkflowProcessingSource: Decodable, Sendable {
  let server: String
  let account: String
  let space: String
  let resourceId: String
  let path: String
  let etag: String
  let sha256: String

  func matches(_ other: Self) -> Bool {
    zip(
      [server, account, space, resourceId, path, etag, sha256],
      [
        other.server, other.account, other.space, other.resourceId, other.path, other.etag,
        other.sha256,
      ]
    ).allSatisfy { workflowExact($0.0, $0.1) }
  }
}

func workflowExact(_ lhs: String, _ rhs: String) -> Bool {
  lhs.utf8.elementsEqual(rhs.utf8)
}

func workflowSafeText(_ text: String, limit: Int) -> Bool {
  (1...limit).contains(text.utf16.count)
    && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    && !text.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
}

/// The companion uses NFC POSIX relative paths; additional vault checks preserve the Files scope.
struct WorkflowProcessingPath: Sendable {
  let segments: [String]

  init(_ path: String) throws {
    segments = path.components(separatedBy: "/")
    guard workflowSafeText(path, limit: 400),
      workflowExact(path, path.precomposedStringWithCanonicalMapping), segments.count <= 33
    else { throw WorkflowProcessingError.configurationMismatch }
    for part in segments {
      try EndpointPolicy.validateName(part)
      guard part.utf16.count <= 150,
        part.rangeOfCharacter(
          from: CharacterSet(charactersIn: ":?*<>|\"#%")) == nil
      else { throw WorkflowProcessingError.configurationMismatch }
    }
  }

  init(binding: WorkflowFolderBinding) throws {
    try EndpointPolicy(server: binding.server).resource(binding.folder, in: binding.space.davRoot)
    try self.init(
      binding.folder.cloudPathSegments.dropFirst(binding.space.davRoot.cloudPathSegments.count)
        .joined(separator: "/"))
  }

  var value: String { segments.joined(separator: "/") }

  func contains(_ other: Self, direct: Bool = false) -> Bool {
    other.segments.count > segments.count
      && (!direct || other.segments.count == segments.count + 1)
      && zip(segments, other.segments).allSatisfy { workflowExact($0.0, $0.1) }
  }

  func destination(_ filename: String) throws -> Self {
    guard filename.utf16.count > 4, filename.lowercased().hasSuffix(".pdf"),
      !filename.contains("/")
    else { throw WorkflowProcessingError.invalidFilename }
    do {
      return try Self(value + "/" + filename)
    } catch {
      throw WorkflowProcessingError.invalidFilename
    }
  }
}
