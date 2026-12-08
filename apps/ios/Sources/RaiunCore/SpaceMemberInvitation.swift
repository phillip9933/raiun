import Foundation

public enum SpaceMemberInvitationError: Error, Equatable, Sendable {
  case unavailable, alreadyGranted, changed, outcomeUncertain
}

/// Records one reviewed directory identity and one role in a specific project Space.
public struct SpaceMemberInvitation: Sendable {
  public let recipient: SpaceMemberInviteRecipient
  public let role: SpaceMemberRole
  public let space: CloudSpace

  fileprivate init(
    recipient: SpaceMemberInviteRecipient, role: SpaceMemberRole, space: CloudSpace
  ) {
    self.recipient = recipient
    self.role = role
    self.space = space
  }

  func matches(_ row: SpaceMember) -> Bool {
    row.hasDirectOrdinaryIdentity && row.kind == recipient.kind
      && SpaceMemberRoleChange.same(row.identityID, recipient.id)
      && row.roles.elementsEqual([role.id], by: SpaceMemberRoleChange.same)
  }
}

extension SpaceMembersListing {
  static let inviteAction = "libre.graph/driveItem/permissions/create"

  public var canInviteMember: Bool {
    server != nil && space.isProject == true && inviteRecipientCounts != nil
      && allowedRoles?.isEmpty == false
      && allowedActions?.contains(where: { SpaceMemberRoleChange.same($0, Self.inviteAction) })
        == true
  }

  public func prepareInvitation(recipient: SpaceMemberInviteRecipient, roleID: String) throws
    -> SpaceMemberInvitation
  {
    guard canInviteMember, let server, let recipientCounts = inviteRecipientCounts,
      let role = allowedRoles?.first(where: { SpaceMemberRoleChange.same($0.id, roleID) })
    else { throw SpaceMemberInvitationError.unavailable }
    guard SpaceMemberRoleChange.same(accountID, recipient.accountID),
      SpaceMemberRoleChange.same(server.absoluteString, recipient.server.absoluteString),
      space.sameInvitationScope(recipient.space)
    else { throw SpaceMemberInvitationError.changed }
    guard recipientCounts[Data(recipient.id.utf8)] == nil else {
      throw SpaceMemberInvitationError.alreadyGranted
    }
    _ = try SpaceMembersEndpoint(server: server, driveID: space.id, invite: true)
    _ = try SpaceMembersEndpoint.inviteBody(role: role.id, id: recipient.id, kind: recipient.kind)
    return SpaceMemberInvitation(recipient: recipient, role: role, space: space)
  }
}

extension CloudSpace {
  func sameInvitationScope(_ other: Self) -> Bool {
    isProject == true && other.isProject == true
      && SpaceMemberRoleChange.same(id, other.id)
      && SpaceMemberRoleChange.same(name, other.name)
      && SpaceMemberRoleChange.same(rootItemID, other.rootItemID)
      && SpaceMemberRoleChange.same(davRoot.absoluteString, other.davRoot.absoluteString)
  }
}
