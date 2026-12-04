import Foundation

@testable import RaiunCore

enum GuestMutationFixtures {
  static let updateAction = "libre.graph/driveItem/permissions/update"
  static let deleteAction = "libre.graph/driveItem/permissions/delete"
  static let unknownRole = "11111111-2222-3333-4444-555555555555"
  static var draft: GuestPermissionUpdateDraft {
    GuestPermissionUpdateDraft(roleID: GuestCreateFixtures.editor, expirationDateTime: nil)
  }
  static var roles: [[String: Any]] {
    GuestPermissionsFixtures.roles + [
      ["id": GuestCreateFixtures.editor, "displayName": "Can edit"]
    ]
  }

  static func expected(extra: [String: Any] = [:]) throws -> GuestPermission {
    try GuestPermissionsParser.parse(
      GuestPermissionsFixtures.response(rows: [GuestPermissionsFixtures.guest(extra: extra)])
    )
    .guests[0]
  }

  static func listing(
    rows: [[String: Any]] = [GuestPermissionsFixtures.guest()],
    extra: [String: Any] = [:]
  ) -> HTTPResponse {
    var root: [String: Any] = [
      GuestCreateFixtures.actionKey: [updateAction, deleteAction],
      GuestPermissionsFixtures.roleKey: roles, "value": rows,
    ]
    root.merge(extra) { _, new in new }
    return GuestPermissionsFixtures.json(root)
  }

  static func updated(extra: [String: Any] = [:]) -> HTTPResponse {
    var fields: [String: Any] = [
      "roles": [GuestCreateFixtures.editor], "expirationDateTime": NSNull(),
    ]
    fields.merge(extra) { _, new in new }
    return GuestPermissionsFixtures.json(GuestPermissionsFixtures.guest(extra: fields))
  }

  static func metadata(item: CloudItem? = nil, listing: HTTPResponse? = nil) -> [HTTPResponse] {
    GuestCreateFixtures.metadata(item: item, preflight: listing ?? Self.listing())
  }

  static func client(_ transport: GuestCreateFixtureTransport) -> GuestPermissionMutationClient {
    GuestPermissionMutationClient(
      account: FileVersionsFixtures.account, metadataTransport: transport,
      permissionsTransport: transport, mutationTransport: transport,
      now: { GuestCreateFixtures.now })
  }
}
