import Foundation

public struct SpaceMember: Sendable {
  public enum Kind: Equatable, Sendable { case user, group }
  public let id: String
  public let identityID: String
  public let name: String
  public let kind: Kind
  public let roles: [String]
  public var key: Data { Data(id.utf8) }
  var hasDirectOrdinaryIdentity = false
  var hasUnambiguousRemovalIdentity = false
}

public struct SpaceMemberRole: Sendable {
  public let id: String
  public let name: String
  public var key: Data { Data(id.utf8) }
}

/// Read-only metadata, not effective access, mutation authority or an atomic snapshot.
public struct SpaceMembersListing: Sendable {
  public let accountID: String
  public let space: CloudSpace
  public let members: [SpaceMember]
  /// nil means the annotation was not supplied; an empty array was explicitly supplied.
  public let allowedRoles: [SpaceMemberRole]?
  public let allowedActions: [String]?
  let server: URL?
  let inviteRecipientCounts: [Data: Int]?
  let permissionKeys: Set<Data>?

  init(
    accountID: String, space: CloudSpace, members: [SpaceMember],
    allowedRoles: [SpaceMemberRole]?, allowedActions: [String]?, server: URL? = nil,
    inviteRecipientCounts: [Data: Int]? = nil, permissionKeys: Set<Data>? = nil
  ) {
    self.accountID = accountID
    self.space = space
    self.members = members
    self.allowedRoles = allowedRoles
    self.allowedActions = allowedActions
    self.server = server
    self.inviteRecipientCounts = inviteRecipientCounts
    self.permissionKeys = permissionKeys
  }
}

/// Read project Space membership and apply confirmed single-member changes.
public struct SpaceMembersClient: Sendable {
  private let account: CloudAccount
  private let vault: EncryptedSpaceMembership?
  private let metadataTransport: any HTTPTransport
  private let permissionsTransport: any HTTPTransport

  public init(
    account: CloudAccount, metadataTransport: any HTTPTransport = URLSessionTransport(),
    permissionsTransport: (any HTTPTransport)? = nil, vault: EncryptedSpaceMembership? = nil
  ) {
    self.account = account
    self.vault = vault
    self.metadataTransport = metadataTransport
    self.permissionsTransport =
      permissionsTransport ?? SpaceMembersTransport(server: account.server)
  }

  public func list(
    in space: CloudSpace, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void = {}
  ) async throws -> SpaceMembersListing {
    try await list(
      in: space, credential: credential, requireExactResponseURL: false,
      requireCurrent: requireCurrent)
  }

  private func list(
    in space: CloudSpace, credential: AccessCredential, requireExactResponseURL: Bool,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> SpaceMembersListing {
    try Task.checkCancellation()
    let policy = try EndpointPolicy(server: account.server)
    try policy.davRoot(space.davRoot)
    guard SpaceMembersParser.validText(account.id, maximum: 4_096),
      SpaceMembersParser.validText(space.rootItemID, maximum: 4_096)
    else { throw CloudError.invalidEndpoint }
    let endpoint = try SpaceMembersEndpoint(server: account.server, driveID: space.id)
    let requireExactResponseURL = requireExactResponseURL || vault != nil
    let fresh: CloudSpace
    if let vault {
      guard
        vault.accepts(id: space.id, root: space.rootItemID, name: space.name, url: space.davRoot)
      else { throw EncryptedSpaceProofError.staleLocator }
      try await OpenCloudClient(account: account, transport: metadataTransport)
        .verifyEncryptedProject(
          vault, credential: credential, requireCurrent: requireCurrent)
      fresh = vault.space
    } else {
      let discovery = try await send(
        request(policy.graphEndpoint(), credential: credential), using: metadataTransport,
        requireExactResponseURL: requireExactResponseURL, requireCurrent: requireCurrent)
      fresh = try SpaceMembersParser.project(discovery, captured: space, policy: policy)
    }
    try Task.checkCancellation()
    let request = try request(endpoint.url, credential: credential)
    try SpaceMembersEndpoint.admit(request, server: account.server)
    let response = try await send(
      request, using: permissionsTransport, requireExactResponseURL: requireExactResponseURL,
      requireCurrent: requireCurrent)
    let parsed = try SpaceMembersParser.permissions(response)
    try Task.checkCancellation()
    return SpaceMembersListing(
      accountID: account.id, space: fresh, members: parsed.members,
      allowedRoles: parsed.roles, allowedActions: parsed.actions, server: account.server,
      inviteRecipientCounts: parsed.recipientCounts, permissionKeys: parsed.permissionKeys)
  }

  private func request(_ url: URL, credential: AccessCredential) throws -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    return request
  }

  private func send(
    _ request: URLRequest, using transport: any HTTPTransport, requireExactResponseURL: Bool,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> HTTPResponse {
    try await requireCurrent()
    try Task.checkCancellation()
    let response: HTTPResponse
    do {
      response = try await transport.send(
        request, maximumResponseBytes: SpaceMembersParser.maximumBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    guard response.body.count <= SpaceMembersParser.maximumBytes else {
      throw CloudError.responseTooLarge
    }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    if requireExactResponseURL || response.url != nil {
      guard let requestURL = request.url,
        response.url?.absoluteString.utf8.elementsEqual(requestURL.absoluteString.utf8) == true
      else { throw CloudError.invalidResponse }
    }
    try await requireCurrent()
    try Task.checkCancellation()
    return response
  }
}

extension SpaceMembersClient {
  /// The caller supplies this plan after the user confirms the member and role.
  /// After an uncertain result, reload the Space before asking for another confirmation.
  public func updateRole(
    _ change: SpaceMemberRoleChange, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> SpaceMembersListing {
    try Task.checkCancellation()
    guard change.accountID.utf8.elementsEqual(account.id.utf8),
      change.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw SpaceMemberRoleChangeError.changed }

    let current = try await list(
      in: change.space, credential: credential, requireCurrent: requireCurrent)
    let refreshed = try current.prepareRoleChange(
      permissionID: change.member.id, roleID: change.role.id)
    guard refreshed.member.sameGrant(as: change.member),
      refreshed.member.name.utf8.elementsEqual(change.member.name.utf8),
      refreshed.member.roles.elementsEqual(change.member.roles, by: SpaceMemberRoleChange.same),
      refreshed.role.name.utf8.elementsEqual(change.role.name.utf8)
    else { throw SpaceMemberRoleChangeError.changed }

    let endpoint = try SpaceMembersEndpoint(
      server: account.server, driveID: current.space.id, permissionID: refreshed.member.id)
    var mutation = try request(endpoint.url, credential: credential)
    mutation.httpMethod = "PATCH"
    mutation.setValue("application/json", forHTTPHeaderField: "Content-Type")
    mutation.httpBody = try SpaceMembersEndpoint.roleBody(refreshed.role.id)
    try SpaceMembersEndpoint.admit(mutation, server: account.server)
    try await vault?.recheck(
      current.space, account: account, credential: credential,
      transport: metadataTransport, requireCurrent: requireCurrent)
    try await requireCurrent()
    try Task.checkCancellation()

    do {
      // From dispatch onward the server may have accepted the update.
      let response = try await permissionsTransport.send(
        mutation, maximumResponseBytes: SpaceMembersParser.maximumBytes)
      try await requireCurrent()
      try Task.checkCancellation()
      guard
        response.url?.absoluteString.utf8.elementsEqual(endpoint.url.absoluteString.utf8) == true
      else { throw SpaceMemberRoleChangeError.outcomeUncertain }
      let updated = try SpaceMembersParser.updatedMember(response)
      guard change.matchesUpdate(updated) else { throw SpaceMemberRoleChangeError.outcomeUncertain }

      let verified = try await list(
        in: current.space, credential: credential, requireCurrent: requireCurrent)
      guard verified.members.contains(where: change.matchesUpdate) else {
        throw SpaceMemberRoleChangeError.outcomeUncertain
      }
      try await requireCurrent()
      try Task.checkCancellation()
      return verified
    } catch { throw SpaceMemberRoleChangeError.outcomeUncertain }
  }

  /// Submits one confirmed invite and verifies its new grant before publishing a result.
  public func inviteMember(
    _ invitation: SpaceMemberInvitation, credential: AccessCredential,
    directory: SpaceMemberInviteDirectoryClient? = nil,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> SpaceMembersListing {
    try Task.checkCancellation()
    let recipient = invitation.recipient
    guard recipient.accountID.utf8.elementsEqual(account.id.utf8),
      recipient.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw SpaceMemberInvitationError.changed }

    let current = try await list(
      in: invitation.space, credential: credential, requireCurrent: requireCurrent)
    let fresh = try current.prepareInvitation(recipient: recipient, roleID: invitation.role.id)
    let directory = directory ?? SpaceMemberInviteDirectoryClient(account: account)
    guard fresh.role.name.utf8.elementsEqual(invitation.role.name.utf8),
      try await directory.revalidate(
        recipient, in: current, credential: credential, requireCurrent: requireCurrent) != nil
    else { throw SpaceMemberInvitationError.changed }

    let endpoint = try SpaceMembersEndpoint(
      server: account.server, driveID: current.space.id, invite: true)
    var mutation = try request(endpoint.url, credential: credential)
    mutation.httpMethod = "POST"
    mutation.setValue("application/json", forHTTPHeaderField: "Content-Type")
    mutation.httpBody = try SpaceMembersEndpoint.inviteBody(
      role: fresh.role.id, id: recipient.id, kind: recipient.kind)
    try SpaceMembersEndpoint.admit(mutation, server: account.server)
    try await vault?.recheck(
      current.space, account: account, credential: credential,
      transport: metadataTransport, requireCurrent: requireCurrent)
    try await requireCurrent()
    try Task.checkCancellation()

    do {
      let response = try await permissionsTransport.send(
        mutation, maximumResponseBytes: SpaceMembersParser.maximumBytes)
      try await requireCurrent()
      try Task.checkCancellation()
      guard
        response.url?.absoluteString.utf8.elementsEqual(endpoint.url.absoluteString.utf8) == true
      else { throw SpaceMemberInvitationError.outcomeUncertain }
      let created = try SpaceMembersParser.invitedMember(response)
      guard invitation.matches(created) else { throw SpaceMemberInvitationError.outcomeUncertain }

      let verified = try await list(
        in: current.space, credential: credential, requireCurrent: requireCurrent)
      guard verified.space.sameInvitationScope(current.space),
        verified.inviteRecipientCounts?[Data(recipient.id.utf8)] == 1,
        verified.members.contains(where: { $0.key == created.key && invitation.matches($0) })
      else { throw SpaceMemberInvitationError.outcomeUncertain }
      try await requireCurrent()
      try Task.checkCancellation()
      return verified
    } catch { throw SpaceMemberInvitationError.outcomeUncertain }
  }
}

extension SpaceMembersClient {
  /// Removes one confirmed grant. Refresh before offering another attempt after uncertainty.
  public func removeMember(
    _ removal: SpaceMemberRemoval, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> SpaceMembersListing {
    try Task.checkCancellation()
    guard SpaceMemberRoleChange.same(removal.accountID, account.id),
      SpaceMemberRoleChange.same(removal.server.absoluteString, account.server.absoluteString)
    else { throw SpaceMemberRemovalError.changed }

    let current = try await list(
      in: removal.space, credential: credential, requireExactResponseURL: true,
      requireCurrent: requireCurrent)
    guard let fresh = try? current.prepareRemoval(permissionID: removal.member.id),
      removal.matches(fresh)
    else { throw SpaceMemberRemovalError.changed }

    let endpoint = try SpaceMembersEndpoint(
      server: account.server, driveID: current.space.id, permissionID: fresh.member.id)
    var mutation = try request(endpoint.url, credential: credential)
    mutation.httpMethod = "DELETE"
    try SpaceMembersEndpoint.admit(mutation, server: account.server)
    try await vault?.recheck(
      current.space, account: account, credential: credential,
      transport: metadataTransport, requireCurrent: requireCurrent)
    try await requireCurrent()
    try Task.checkCancellation()

    do {
      let response = try await permissionsTransport.send(mutation, maximumResponseBytes: 1)
      try await requireCurrent()
      try Task.checkCancellation()
      guard response.status == 204, response.body.isEmpty, response.contentRange == nil,
        response.url?.absoluteString.utf8.elementsEqual(endpoint.url.absoluteString.utf8) == true
      else { throw SpaceMemberRemovalError.outcomeUncertain }

      let verified = try await list(
        in: current.space, credential: credential, requireExactResponseURL: true,
        requireCurrent: requireCurrent)
      // The display list omits links and unsupported identities. Verify against
      // the complete permission ID inventory, with the same exact root.
      guard current.space.sameInvitationScope(verified.space),
        verified.permissionKeys?.contains(removal.member.key) == false
      else { throw SpaceMemberRemovalError.outcomeUncertain }
      try await requireCurrent()
      try Task.checkCancellation()
      return verified
    } catch { throw SpaceMemberRemovalError.outcomeUncertain }
  }
}
