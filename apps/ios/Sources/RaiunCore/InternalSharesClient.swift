import Foundation

/// Explicit ordinary user/group grant actions only. No permission updates,
/// optimistic list changes, retries or atomic If-Match guarantee are provided.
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
    let matches = inspection.rows.filter { InternalSharePolicy.equal($0.id, captured.id) }
    guard matches.count == 1, let fresh = matches.first else {
      throw InternalShareError.unverifiedShare
    }
    try InternalSharePolicy.managed(fresh, item: inspection.item)
    guard InternalSharePolicy.sameGrant(captured, fresh) else {
      throw InternalShareError.unverifiedShare
    }
    let request = try InternalShareActionPolicy.request(
      server: account.server, shareID: fresh.id, credential: credential)
    return try await action(request) {
      try InternalShareResponseParser.revoked($0, shareID: fresh.id, resourceID: inspection.item.id)
    }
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
    } catch let error as InternalShareError {
      if case .serverRejected = error { throw error }
      throw InternalShareError.outcomeUncertain
    } catch let error as ItemSharingError {
      if case .ocs(let status) = error,
        InternalShareResponseParser.rejectionStatuses.contains(status)
      {
        throw InternalShareError.serverRejected(status)
      }
      throw InternalShareError.outcomeUncertain
    } catch { throw InternalShareError.outcomeUncertain }
  }
}
