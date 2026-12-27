import Foundation

/// Check each ordinary nested ancestor once per explicit queue refresh.
struct WorkflowProcessingPathAdmission {
  static let maximumParents = 24

  private let inbox: WorkflowProcessingPath
  private var ordinaryParents: [String: Bool] = [:]
  private var remaining = Self.maximumParents
  private(set) var hasMore = false

  init(inbox: WorkflowProcessingPath) {
    self.inbox = inbox
  }

  mutating func admits(
    _ value: String, verifyParent: @Sendable (String) async throws -> Void,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> Bool {
    try Task.checkCancellation()
    guard let path = try? WorkflowProcessingPath(value), inbox.contains(path) else { return false }
    let nestedParents = path.segments.dropFirst(inbox.segments.count).dropLast()
    var parent = inbox.value
    for segment in nestedParents {
      parent += "/" + segment
      if let safe = ordinaryParents[parent] {
        guard safe else { return false }
        continue
      }
      guard remaining > 0 else {
        hasMore = true
        return false
      }
      remaining -= 1
      let safe = try await workflowOrdinaryPath(
        parent, verify: verifyParent, requireCurrent: requireCurrent)
      ordinaryParents[parent] = safe
      if !safe { return false }
    }
    return true
  }
}

func workflowOrdinaryPath(
  _ path: String, verify: @Sendable (String) async throws -> Void,
  requireCurrent: @Sendable () async throws -> Void
) async throws -> Bool {
  try Task.checkCancellation()
  try await requireCurrent()
  let verified: Bool
  do {
    try await verify(path)
    verified = true
  } catch is CancellationError {
    throw CancellationError()
  } catch {
    verified = false
  }
  try await requireCurrent()
  try Task.checkCancellation()
  return verified
}
