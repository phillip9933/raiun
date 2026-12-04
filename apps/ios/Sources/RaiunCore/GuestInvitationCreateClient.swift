import Foundation

/// One explicit sender POST after fresh discovery. No retry, UI or recipient access.
public struct GuestInvitationCreateClient: Sendable {
  private let account: CloudAccount
  private let inventory: GuestPermissionsClient
  private let createTransport: any HTTPTransport
  private let now: @Sendable () -> Date

  public init(
    account: CloudAccount, metadataTransport: any HTTPTransport = URLSessionTransport(),
    permissionsTransport: (any HTTPTransport)? = nil,
    createTransport: (any HTTPTransport)? = nil, now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.account = account
    inventory = GuestPermissionsClient(
      account: account, transport: metadataTransport, permissionsTransport: permissionsTransport)
    self.createTransport = createTransport ?? GuestInvitationCreateTransport(server: account.server)
    self.now = now
  }

  public func create(
    _ draft: GuestInvitationCreateDraft, for item: CloudItem, in space: CloudSpace,
    credential: AccessCredential
  ) async throws -> GuestInvitationCreateReceipt {
    try Task.checkCancellation()
    try GuestInvitationCreatePolicy.validate(draft, now: now())
    let inspection = try await inventory.inspect(for: item, in: space, credential: credential)
    try Task.checkCancellation()
    try GuestInvitationCreateResponse.requireAllowed(
      inspection.response, listing: inspection.listing, draft: draft)
    try GuestInvitationCreatePolicy.validate(draft, now: now())
    let request = try GuestInvitationCreatePolicy.request(
      server: account.server, driveID: inspection.listing.space.id,
      itemID: inspection.listing.item.id, draft: draft, credential: credential)
    try Task.checkCancellation()
    do {
      let response = try await createTransport.send(
        request, maximumResponseBytes: GuestInvitationCreateResponse.maximumBytes)
      try Task.checkCancellation()
      let permission = try GuestInvitationCreateResponse.created(
        response, listing: inspection.listing, draft: draft)
      try Task.checkCancellation()
      return GuestInvitationCreateReceipt(
        accountID: account.id, server: account.server, space: inspection.listing.space,
        item: inspection.listing.item, permission: permission)
    } catch {
      // The handler can fail identity conversion after CreateShare has succeeded.
      // Even an HTTP error cannot prove that no share or invitation was created.
      throw GuestInvitationCreateError.outcomeUncertain
    }
  }
}
