import Foundation

/// Explicit ordinary user/group grant actions with fresh preflight checks.
/// An acknowledgement requires a list refresh. The server does not provide CAS.
public struct InternalSharesClient: Sendable {
  private let account: CloudAccount
  private let metadataTransport: any HTTPTransport
  private let actionTransport: any HTTPTransport

  public init(
    account: CloudAccount, metadataTransport: any HTTPTransport = URLSessionTransport(),
    actionTransport: (any HTTPTransport)? = nil
  ) {
    self.account = account
    self.metadataTransport = metadataTransport
    self.actionTransport = actionTransport ?? InternalShareActionTransport(server: account.server)
  }

  /// Metadata eligibility for a revoke control, not authorization. Revoke still
  /// fetches the current grant and lets the server enforce the caller's rights.
  public static func canRevoke(_ row: ItemShareRow, for item: CloudItem) -> Bool {
    guard !item.isEncryptedBoundary else { return false }
    do {
      try InternalSharePolicy.managed(row, item: item)
      return true
    } catch { return false }
  }

  /// Eligibility for a requested create mask. The server still authorizes the grant.
  public static func allowsCreatePermissions(_ permissions: Int, forFolder folder: Bool) -> Bool {
    InternalSharePolicy.permissions(permissions, folder: folder)
  }

  /// Metadata eligibility for editing. Submission still checks the fresh grant,
  /// the Space root, and the server's authorization.
  public static func canUpdatePermissions(_ row: ItemShareRow, for item: CloudItem) -> Bool {
    row.hasOrdinaryRecipient && canRevoke(row, for: item)
  }

  /// The caller supplies its currently selected search context, not a free-form
  /// recipient. Account/navigation/query generation admission remains its job.
  public func create(
    _ recipient: ShareRecipient, permissions: Int, context: RecipientSearchContext,
    for item: CloudItem, in space: CloudSpace, credential: AccessCredential
  ) async throws -> InternalShareAcknowledgement {
    try Task.checkCancellation()
    try InternalSharePolicy.recipient(
      recipient, context: context, account: account, item: item, space: space)
    guard Self.allowsCreatePermissions(permissions, forFolder: item.isFolder) else {
      throw InternalShareError.invalidPermissions
    }
    let inspection = try await inspect(item, in: space, credential: credential)
    try InternalSharePolicy.recipient(
      recipient, context: context, account: account, item: inspection.item, space: inspection.space)
    let fields = [
      "space": inspection.item.id, "shareType": String(recipient.kind.rawValue),
      "shareWith": recipient.id, "permissions": String(permissions),
    ]
    let request = try InternalShareActionPolicy.request(
      server: account.server, fields: fields, credential: credential)
    return try await action(request) {
      try InternalShareResponseParser.created(
        $0, item: inspection.item, recipient: recipient, permissions: permissions)
    }
  }

  /// Re-read and compare the selected direct grant before sending its deletion.
  /// An acknowledgement still requires a fresh list before the UI removes it.
  public func revoke(
    _ captured: ItemShareRow, for item: CloudItem, in space: CloudSpace,
    credential: AccessCredential
  ) async throws -> InternalShareAcknowledgement {
    try Task.checkCancellation()
    try InternalSharePolicy.managed(captured, item: item)
    let inspection = try await inspect(item, in: space, credential: credential)
    let fresh = try currentGrant(captured, in: inspection)
    let request = try InternalShareActionPolicy.request(
      server: account.server, shareID: fresh.id, credential: credential)
    return try await action(request) {
      try InternalShareResponseParser.revoked(
        $0, grant: fresh, resourceID: inspection.item.id)
    }
  }

  /// Revoke a grant already selected from a complete account-wide outgoing list.
  /// The caller revalidates that exact row immediately before invoking this method.
  func revokeAccountInventoryGrant(
    _ grant: ItemShareRow, resourceID: String, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> InternalShareAcknowledgement {
    try Task.checkCancellation()
    guard grant.kind == .user || grant.kind == .group,
      let grantResource = grant.resourceID, InternalSharePolicy.equal(grantResource, resourceID),
      grant.association == .inspectedResource,
      let recipient = grant.recipientID, InternalSharePolicy.text(recipient)
    else { throw InternalShareError.unverifiedShare }
    let request = try InternalShareActionPolicy.request(
      server: account.server, shareID: grant.id, credential: credential)
    try await requireCurrent()
    try Task.checkCancellation()
    let acknowledgement = try await action(request) {
      try InternalShareResponseParser.revoked($0, grant: grant, resourceID: resourceID)
    }
    do {
      try await requireCurrent()
      try Task.checkCancellation()
    } catch {
      throw InternalShareError.outcomeUncertain
    }
    return acknowledgement
  }

  /// Change only the permissions of an existing direct user or group grant.
  /// Recheck app admission after the metadata reads and refresh after the action.
  public func updatePermissions(
    _ captured: ItemShareRow, permissions: Int, for item: CloudItem, in space: CloudSpace,
    credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void = {}
  ) async throws -> InternalShareAcknowledgement {
    try Task.checkCancellation()
    guard Self.canUpdatePermissions(captured, for: item),
      !InternalSharePolicy.equal(item.id, space.rootItemID)
    else {
      throw InternalShareError.unverifiedShare
    }
    guard InternalSharePolicy.permissions(permissions, folder: item.isFolder),
      captured.permissions != .recognizedBits(permissions)
    else { throw InternalShareError.invalidPermissions }
    let inspection = try await inspect(item, in: space, credential: credential)
    let fresh = try currentGrant(captured, in: inspection)
    guard fresh.hasOrdinaryRecipient else { throw InternalShareError.unverifiedShare }
    let request = try InternalShareActionPolicy.updateRequest(
      server: account.server, shareID: captured.id, permissions: permissions, credential: credential
    )
    try await requireCurrent()
    try Task.checkCancellation()
    return try await action(request) {
      try InternalShareResponseParser.updated(
        $0, grant: fresh, item: inspection.item, permissions: permissions)
    }
  }

  private func currentGrant(_ captured: ItemShareRow, in inspection: ItemSharingInspection) throws
    -> ItemShareRow
  {
    let matches = inspection.rows.filter { InternalSharePolicy.equal($0.id, captured.id) }
    guard matches.count == 1, let fresh = matches.first else {
      throw InternalShareError.unverifiedShare
    }
    try InternalSharePolicy.managed(fresh, item: inspection.item)
    guard InternalSharePolicy.sameGrant(captured, fresh) else {
      throw InternalShareError.unverifiedShare
    }
    return fresh
  }

  private func inspect(_ item: CloudItem, in space: CloudSpace, credential: AccessCredential)
    async throws -> ItemSharingInspection
  {
    try Task.checkCancellation()
    let result = try await ItemSharingClient(account: account, transport: metadataTransport)
      .inspect(item, in: space, credential: credential)
    try Task.checkCancellation()
    return result
  }

  private func action<Value: Sendable>(
    _ request: URLRequest, parse: (HTTPResponse) throws -> Value
  ) async throws -> Value {
    try InternalShareActionPolicy.admit(request, server: account.server)
    try Task.checkCancellation()
    do {
      let response = try await actionTransport.send(
        request, maximumResponseBytes: InternalShareResponseParser.maximumBytes)
      try Task.checkCancellation()
      let result = try parse(response)
      try Task.checkCancellation()
      return result
    } catch {
      // Reva can report even a 404 after UpdateShare succeeds and the final Stat fails.
      guard request.httpMethod != "PUT" else { throw InternalShareError.outcomeUncertain }
      if let shareError = error as? InternalShareError, case .serverRejected = shareError {
        throw shareError
      }
      if let sharingError = error as? ItemSharingError, case .ocs(let status) = sharingError,
        InternalShareResponseParser.rejectionStatuses.contains(status)
      {
        throw InternalShareError.serverRejected(status)
      }
      throw InternalShareError.outcomeUncertain
    }
  }
}
