import Foundation

enum GuestPermissionMutationResponse {
  static let maximumBytes = GuestPermissionsParser.maximumBytes
  private static let actionKey = "@libre.graph.permissions.actions.allowedValues"

  static func requireAllowed(
    _ response: HTTPResponse, listing: GuestPermissionsListing, expected: GuestPermission,
    draft: GuestPermissionUpdateDraft?
  ) throws -> GuestPermission {
    let root = try object(response)
    guard let actions = root[actionKey] as? [String], actions.count <= 256,
      Set(actions.map { Data($0.utf8) }).count == actions.count,
      actions.allSatisfy({
        !$0.isEmpty && $0.utf8.count <= 1_024
          && !$0.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.union(.newlines).contains($0)
          })
      })
    else { throw CloudError.invalidResponse }
    let action = "libre.graph/driveItem/permissions/" + (draft == nil ? "delete" : "update")
    guard actions.contains(where: { $0.utf8.elementsEqual(action.utf8) }) else {
      throw GuestPermissionMutationError.notAllowed
    }
    let matches = listing.guests.filter { $0.key == expected.key }
    guard matches.count == 1, let current = matches.first, same(current, expected) else {
      throw GuestPermissionMutationError.stalePermission
    }
    if let draft {
      guard listing.roles.contains(where: { $0.id.utf8.elementsEqual(draft.roleID.utf8) }) else {
        throw GuestPermissionMutationError.notAllowed
      }
    }
    return current
  }

  static func updated(
    _ response: HTTPResponse, listing: GuestPermissionsListing,
    previous: GuestPermission, draft: GuestPermissionUpdateDraft
  ) throws -> GuestPermission {
    let row = try object(response)
    guard row["value"] == nil else { throw CloudError.invalidResponse }
    let converted: [String: Any] = [
      "value": [row],
      "@libre.graph.permissions.roles.allowedValues":
        listing.roles.map { ["id": $0.id, "displayName": $0.name] },
    ]
    let body = try JSONSerialization.data(withJSONObject: converted)
    let parsed = try GuestPermissionsParser.parse(HTTPResponse(status: 200, body: body))
    guard parsed.guests.count == 1, let permission = parsed.guests.first,
      permission.key == previous.key,
      permission.email.utf8.elementsEqual(previous.email.utf8),
      permission.roles.count == 1, permission.roles[0].utf8.elementsEqual(draft.roleID.utf8),
      equal(permission.expirationDateTime, draft.expirationDateTime)
    else { throw CloudError.invalidResponse }
    return permission
  }

  static func revoked(_ response: HTTPResponse) throws {
    guard response.status == 204, response.contentRange == nil, response.body.isEmpty else {
      throw CloudError.invalidResponse
    }
  }

  private static func same(_ lhs: GuestPermission, _ rhs: GuestPermission) -> Bool {
    lhs.key == rhs.key && lhs.email.utf8.elementsEqual(rhs.email.utf8)
      && lhs.roles.map { Data($0.utf8) } == rhs.roles.map { Data($0.utf8) }
      && equal(lhs.expirationDateTime, rhs.expirationDateTime)
  }

  private static func equal(_ lhs: String?, _ rhs: String?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): true
    case (.some(let a), .some(let b)): a.utf8.elementsEqual(b.utf8)
    default: false
    }
  }

  private static func object(_ response: HTTPResponse) throws -> [String: Any] {
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    try GuestPermissionsParser.checkNesting(response.body)
    do {
      guard let root = try JSONSerialization.jsonObject(with: response.body) as? [String: Any],
        root["@odata.nextLink"] == nil, root["@odata.deltaLink"] == nil, root["error"] == nil
      else { throw CloudError.invalidResponse }
      return root
    } catch { throw CloudError.invalidResponse }
  }
}
