import Foundation

/// One explicit sender change. The caller owns account admission and reconciliation barriers.
public struct GuestPermissionMutationClient: Sendable {
  private let account: CloudAccount
  private let inventory: GuestPermissionsClient
  private let mutationTransport: any HTTPTransport
  private let now: @Sendable () -> Date

  public init(
    account: CloudAccount, metadataTransport: any HTTPTransport = URLSessionTransport(),
    permissionsTransport: (any HTTPTransport)? = nil,
    mutationTransport: (any HTTPTransport)? = nil, now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.account = account
    inventory = GuestPermissionsClient(
      account: account, transport: metadataTransport, permissionsTransport: permissionsTransport)
    self.mutationTransport =
      mutationTransport ?? GuestPermissionMutationTransport(server: account.server)
    self.now = now
  }

  public func update(
    _ expected: GuestPermission, to draft: GuestPermissionUpdateDraft,
    for item: CloudItem, in space: CloudSpace, credential: AccessCredential
  ) async throws -> GuestPermissionMutationReceipt {
    try await mutate(expected, draft: draft, item: item, space: space, credential: credential)
  }

  public func revoke(
    _ expected: GuestPermission, for item: CloudItem, in space: CloudSpace,
    credential: AccessCredential
  ) async throws -> GuestPermissionMutationReceipt {
    try await mutate(expected, draft: nil, item: item, space: space, credential: credential)
  }

  private func mutate(
    _ expected: GuestPermission, draft: GuestPermissionUpdateDraft?, item: CloudItem,
    space: CloudSpace, credential: AccessCredential
  ) async throws -> GuestPermissionMutationReceipt {
    try Task.checkCancellation()
    _ = try GuestPermissionsEndpoint.segment(expected.id)
    if let draft { try GuestPermissionMutationPolicy.validate(draft, now: now()) }
    let inspection = try await inventory.inspect(for: item, in: space, credential: credential)
    try Task.checkCancellation()
    let previous = try GuestPermissionMutationResponse.requireAllowed(
      inspection.response, listing: inspection.listing, expected: expected, draft: draft)
    if let draft { try GuestPermissionMutationPolicy.validate(draft, now: now()) }
    let request = try GuestPermissionMutationPolicy.request(
      server: account.server, driveID: inspection.listing.space.id,
      itemID: inspection.listing.item.id, permissionID: previous.id, draft: draft,
      credential: credential)
    try Task.checkCancellation()
    do {
      let response = try await mutationTransport.send(
        request, maximumResponseBytes: GuestPermissionMutationResponse.maximumBytes)
      try Task.checkCancellation()
      let updated: GuestPermission?
      if let draft {
        updated = try GuestPermissionMutationResponse.updated(
          response, listing: inspection.listing, previous: previous, draft: draft)
      } else {
        try GuestPermissionMutationResponse.revoked(response)
        updated = nil
      }
      try Task.checkCancellation()
      return GuestPermissionMutationReceipt(
        accountID: account.id, server: account.server, space: inspection.listing.space,
        item: inspection.listing.item, action: draft == nil ? .revoke : .update,
        previous: previous, updated: updated)
    } catch {
      // UpdateShare may succeed before response identity conversion fails. DELETE can
      // also commit before its response is lost. Never replay either request here.
      throw GuestPermissionMutationError.outcomeUncertain
    }
  }
}
