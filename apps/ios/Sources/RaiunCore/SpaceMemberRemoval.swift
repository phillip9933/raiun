import Foundation

public enum SpaceMemberRemovalError: Error, Equatable, Sendable {
  case unavailable, changed, outcomeUncertain
}

/// Captures one direct grant for confirmation in a specific account and project Space.
public struct SpaceMemberRemoval: Sendable {
  public let member: SpaceMember
  public let role: SpaceMemberRole
  public let space: CloudSpace
  let accountID: String
  let server: URL

  fileprivate init(
    member: SpaceMember, role: SpaceMemberRole, space: CloudSpace, accountID: String, server: URL
  ) {
    self.member = member
    self.role = role
    self.space = space
    self.accountID = accountID
    self.server = server
  }

  func matches(_ fresh: Self) -> Bool {
    space.sameInvitationScope(fresh.space) && member.key == fresh.member.key
      && member.kind == fresh.member.kind
      && SpaceMemberRoleChange.same(member.identityID, fresh.member.identityID)
      && SpaceMemberRoleChange.same(member.name, fresh.member.name)
      && role.key == fresh.role.key && SpaceMemberRoleChange.same(role.name, fresh.role.name)
  }
}

extension SpaceMembersListing {
  private static let removalAction = "libre.graph/driveItem/permissions/delete"

  // Verified OpenCloud Space Viewer and Editor role definitions. A display label
  // or custom role cannot establish that a grant lacks management access.
  private static let removableRoleIDs: Set<String> = [
    "a8d5fe5e-96e3-418d-825b-534dbdf22b99",  // Viewer
    "3de465fc-6e17-4839-8b8a-a77cc497878b",  // Viewer with versions
    "58c63c02-1d89-4572-916a-870abc5a1b7d",  // Editor with versions
    "3284f2d5-0070-4ad8-ac40-c247f7c1fb27",  // Editor without versions
    "8f4701d9-c68f-4109-a482-88e22ee32805",  // Editor without trash
    "a5f73816-4d4b-452d-8973-3b61c3d0bed4",  // Editor without versions or trash
  ]

  public func prepareRemoval(permissionID: String) throws -> SpaceMemberRemoval {
    let key = Data(permissionID.utf8)
    guard let server, space.isProject == true, permissionKeys?.contains(key) == true,
      allowedActions?.contains(Self.removalAction) == true,
      let member = members.first(where: { $0.key == key }), member.hasUnambiguousRemovalIdentity,
      inviteRecipientCounts?[Data(member.identityID.utf8)] == 1,
      member.roles.count == 1, let roleID = member.roles.first,
      Self.removableRoleIDs.contains(roleID),
      let role = allowedRoles?.first(where: { SpaceMemberRoleChange.same($0.id, roleID) })
    else { throw SpaceMemberRemovalError.unavailable }

    _ = try SpaceMembersEndpoint(server: server, driveID: space.id, permissionID: member.id)
    return SpaceMemberRemoval(
      member: member, role: role, space: space, accountID: accountID, server: server)
  }
}
