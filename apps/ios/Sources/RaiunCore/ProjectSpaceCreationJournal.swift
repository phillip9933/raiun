import Foundation

public enum ProjectSpaceCreationJournalError: Error, Equatable, Sendable {
  case invalidState
  case pendingAttempt
  case staleAttempt
  case missingAcknowledgement
}

/// A saved account's exact local identity. The authenticated Graph subject is recorded separately.
public struct ProjectSpaceCreationScope: Codable, Sendable {
  public let accountID: String
  public let server: URL
  public let username: String

  public init(accountID: String, server: URL, username: String) {
    self.accountID = accountID
    self.server = server
    self.username = username
  }

  fileprivate var identity: [Data] {
    [Data(accountID.utf8), Data(server.absoluteString.utf8), Data(username.utf8)]
  }
}

public struct PendingProjectSpaceCreation: Codable, Sendable {
  public let attemptID: UUID
  public let requestedName: String
  public let graphUserID: String
  fileprivate let scope: ProjectSpaceCreationScope
  fileprivate var acknowledgedSpace: CloudSpace?

  public var canVerifyByDiscovery: Bool { acknowledgedSpace != nil }
}

/// Synchronous protected storage operations serialize on the main actor. Reloading has no side effects.
@MainActor
public final class ProjectSpaceCreationJournal {
  public static let maximumStoredBytes = 1_024 * 1_024
  private static let maximumPendingAccounts = 32

  private struct Snapshot: Codable {
    let version: Int
    var pending: [PendingProjectSpaceCreation]
  }

  private let load: @MainActor () throws -> Data?
  private let save: @MainActor (Data) throws -> Void

  /// A load returns nil only after establishing that the protected file is absent.
  /// Save atomically replaces the protected snapshot and throws if completion cannot be established.
  public init(
    load: @escaping @MainActor () throws -> Data?,
    save: @escaping @MainActor (Data) throws -> Void
  ) {
    self.load = load
    self.save = save
  }

  public func pending(for scope: ProjectSpaceCreationScope) throws -> PendingProjectSpaceCreation? {
    try validate(scope)
    return try snapshot().pending.first { $0.scope.identity == scope.identity }
  }

  /// Call after authenticated preflight and require this write to succeed before dispatch.
  public func begin(scope: ProjectSpaceCreationScope, graphUserID: String, name: String) throws
    -> UUID
  {
    try validate(scope)
    guard name.utf8.count <= 4_096 else { throw ProjectSpaceCreationError.invalidName }
    let normalized = try ProjectSpaceCreationClient.normalizedName(name)
    var state = try snapshot()
    guard !state.pending.contains(where: { $0.scope.identity == scope.identity }) else {
      throw ProjectSpaceCreationJournalError.pendingAttempt
    }
    let attempt = UUID()
    state.pending.append(
      PendingProjectSpaceCreation(
        attemptID: attempt, requestedName: normalized, graphUserID: graphUserID, scope: scope,
        acknowledgedSpace: nil))
    try persist(state)
    return attempt
  }

  /// Capture only a typed acknowledgement from the client, before discovery can run.
  public func recordAcknowledgement(
    _ receipt: ProjectSpaceCreationReceipt, for scope: ProjectSpaceCreationScope, attemptID: UUID
  ) throws {
    var state = try snapshot()
    let index = try exactIndex(in: state, scope: scope, attemptID: attemptID)
    let attempt = state.pending[index]
    guard attempt.acknowledgedSpace == nil,
      receipt.accountID.utf8.elementsEqual(scope.accountID.utf8),
      receipt.server.absoluteString.utf8.elementsEqual(scope.server.absoluteString.utf8),
      receipt.graphUserID.utf8.elementsEqual(attempt.graphUserID.utf8)
    else { throw ProjectSpaceCreationJournalError.invalidState }
    state.pending[index].acknowledgedSpace = receipt.space
    try persist(state)
  }

  /// This is only for the initiating operation when it knows the create transport was never called.
  /// A reload, timeout, cancellation or ambiguous response is insufficient evidence.
  public func clearAfterProvenNonDispatch(
    for scope: ProjectSpaceCreationScope, attemptID: UUID
  ) throws {
    try clearUnconfirmed(for: scope, attemptID: attemptID)
  }

  /// A person may clear a local recovery warning after reviewing Spaces. This never contacts
  /// the server. The caller must ensure there is no in-process operation for this attempt.
  public func clearUnconfirmedAfterReview(
    for scope: ProjectSpaceCreationScope, attemptID: UUID
  ) throws {
    try clearUnconfirmed(for: scope, attemptID: attemptID)
  }

  private func clearUnconfirmed(for scope: ProjectSpaceCreationScope, attemptID: UUID) throws {
    var state = try snapshot()
    let index = try exactIndex(in: state, scope: scope, attemptID: attemptID)
    guard state.pending[index].acknowledgedSpace == nil else {
      throw ProjectSpaceCreationJournalError.invalidState
    }
    state.pending.remove(at: index)
    try persist(state)
  }

  /// Reauthenticate and run the client's read-only exact discovery. The final synchronous
  /// admission and compare-and-set run together after discovery returns.
  public func reconcile(
    for scope: ProjectSpaceCreationScope, attemptID: UUID, client: ProjectSpaceCreationClient,
    credential: AccessCredential, requireCurrent: @escaping @MainActor @Sendable () throws -> Void,
    didReconcile: @MainActor @Sendable (CloudSpace) -> Void = { _ in }
  ) async throws -> CloudSpace? {
    try requireCurrent()
    try Task.checkCancellation()
    let state = try snapshot()
    let attempt = state.pending[try exactIndex(in: state, scope: scope, attemptID: attemptID)]
    guard let space = attempt.acknowledgedSpace else {
      throw ProjectSpaceCreationJournalError.missingAcknowledgement
    }
    let account = CloudAccount(id: scope.accountID, server: scope.server, displayName: "")
    let receipt = ProjectSpaceCreationReceipt(
      space: space, account: account, graphUserID: attempt.graphUserID)
    guard
      let visible = try await client.verify(
        receipt, credential: credential, requireCurrent: { try await requireCurrent() })
    else { return nil }
    try requireCurrent()
    try Task.checkCancellation()
    var latest = try snapshot()
    let index = try exactIndex(in: latest, scope: scope, attemptID: attemptID)
    latest.pending.remove(at: index)
    try persist(latest)
    didReconcile(visible)
    return visible
  }

  /// Account-removal recovery discards local metadata after credential access is revoked.
  /// Late acknowledgement or discovery callbacks can only update an existing attempt.
  public func removeAccount(accountID: String) throws {
    guard SpaceMembersParser.validText(accountID, maximum: 4_096) else {
      throw ProjectSpaceCreationJournalError.invalidState
    }
    var state = try snapshot()
    let originalCount = state.pending.count
    state.pending.removeAll { $0.scope.accountID.utf8.elementsEqual(accountID.utf8) }
    if state.pending.count != originalCount { try persist(state) }
  }

  private func exactIndex(
    in state: Snapshot, scope: ProjectSpaceCreationScope, attemptID: UUID
  ) throws -> Int {
    try validate(scope)
    guard
      let index = state.pending.firstIndex(where: {
        $0.attemptID == attemptID && $0.scope.identity == scope.identity
      })
    else { throw ProjectSpaceCreationJournalError.staleAttempt }
    return index
  }

  private func snapshot() throws -> Snapshot {
    guard let data = try load() else { return Snapshot(version: 1, pending: []) }
    guard data.count <= Self.maximumStoredBytes,
      let state = try? JSONDecoder().decode(Snapshot.self, from: data)
    else { throw ProjectSpaceCreationJournalError.invalidState }
    try validate(state)
    return state
  }

  private func persist(_ state: Snapshot) throws {
    try validate(state)
    let data = try JSONEncoder().encode(state)
    guard data.count <= Self.maximumStoredBytes else {
      throw ProjectSpaceCreationJournalError.invalidState
    }
    try save(data)
  }

  private func validate(_ state: Snapshot) throws {
    guard state.version == 1, state.pending.count <= Self.maximumPendingAccounts,
      Set(state.pending.map(\.attemptID)).count == state.pending.count,
      Set(state.pending.map(\.scope.identity)).count == state.pending.count
    else { throw ProjectSpaceCreationJournalError.invalidState }
    for attempt in state.pending {
      try validate(attempt.scope)
      guard SpaceMembersParser.validText(attempt.graphUserID, maximum: 4_096),
        let normalized = try? ProjectSpaceCreationClient.normalizedName(attempt.requestedName),
        normalized.utf8.elementsEqual(attempt.requestedName.utf8)
      else { throw ProjectSpaceCreationJournalError.invalidState }
      if let space = attempt.acknowledgedSpace {
        try validate(space, for: attempt)
      }
    }
  }

  private func validate(_ scope: ProjectSpaceCreationScope) throws {
    guard SpaceMembersParser.validText(scope.accountID, maximum: 4_096),
      SpaceMembersParser.validText(scope.username, maximum: 4_096),
      SpaceMembersParser.validText(scope.server.absoluteString, maximum: 16_384),
      (try? EndpointPolicy(server: scope.server)) != nil
    else { throw ProjectSpaceCreationJournalError.invalidState }
  }

  private func validate(_ space: CloudSpace, for attempt: PendingProjectSpaceCreation) throws {
    guard space.isProject == true,
      space.name.utf8.elementsEqual(attempt.requestedName.utf8),
      SpaceMembersParser.validText(space.id, maximum: 4_096),
      space.rootItemID.utf8.elementsEqual(space.id.utf8),
      SpaceMembersParser.validText(space.davRoot.absoluteString, maximum: 16_384),
      space.davRoot.cloudPathSegments.last?.utf8.elementsEqual(space.id.utf8) == true,
      let policy = try? EndpointPolicy(server: attempt.scope.server),
      (try? policy.davRoot(space.davRoot)) != nil
    else { throw ProjectSpaceCreationJournalError.invalidState }
  }
}
