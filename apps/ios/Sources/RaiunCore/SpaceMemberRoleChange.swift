import Foundation

public enum SpaceMemberRoleChangeError: Error, Equatable, Sendable {
  case unavailable, changed, outcomeUncertain
}

/// A snapshot for one explicit confirmation. A fresh server read must still admit the change.
public struct SpaceMemberRoleChange: Sendable {
  public let member: SpaceMember
  public let role: SpaceMemberRole
  public let space: CloudSpace
  let accountID: String
  let server: URL

  fileprivate init(
    member: SpaceMember, role: SpaceMemberRole, accountID: String, server: URL, space: CloudSpace
  ) {
    self.member = member
    self.role = role
    self.accountID = accountID
    self.server = server
    self.space = space
  }

  static func same(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }

  func matchesUpdate(_ updated: SpaceMember) -> Bool {
    member.sameGrant(as: updated) && updated.roles.elementsEqual([role.id], by: Self.same)
  }
}

extension SpaceMembersListing {
  private static let updateAction = "libre.graph/driveItem/permissions/update"

  public func prepareRoleChange(permissionID: String, roleID: String) throws
    -> SpaceMemberRoleChange
  {
    guard let server,
      allowedActions?.contains(where: { SpaceMemberRoleChange.same($0, Self.updateAction) })
        == true,
      let allowedRoles,
      let role = allowedRoles.first(where: { SpaceMemberRoleChange.same($0.id, roleID) }),
      let member = members.first(where: { SpaceMemberRoleChange.same($0.id, permissionID) }),
      member.hasDirectOrdinaryIdentity, member.roles.count == 1,
      let current = member.roles.first,
      allowedRoles.contains(where: { SpaceMemberRoleChange.same($0.id, current) }),
      !SpaceMemberRoleChange.same(current, role.id)
    else { throw SpaceMemberRoleChangeError.unavailable }

    _ = try SpaceMembersEndpoint(server: server, driveID: space.id, permissionID: member.id)
    _ = try SpaceMembersEndpoint.roleBody(role.id)
    return SpaceMemberRoleChange(
      member: member, role: role, accountID: accountID, server: server, space: space)
  }
}

extension SpaceMember {
  func sameGrant(as other: Self) -> Bool {
    hasDirectOrdinaryIdentity && other.hasDirectOrdinaryIdentity
      && key == other.key && SpaceMemberRoleChange.same(identityID, other.identityID)
      && kind == other.kind
  }
}
