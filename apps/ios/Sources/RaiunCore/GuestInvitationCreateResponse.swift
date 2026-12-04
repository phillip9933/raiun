import Foundation

enum GuestInvitationCreateResponse {
  static let maximumBytes = GuestPermissionsParser.maximumBytes
  private static let actionKey = "@libre.graph.permissions.actions.allowedValues"
  private static let roleKey = "@libre.graph.permissions.roles.allowedValues"

  static func requireAllowed(
    _ response: HTTPResponse, listing: GuestPermissionsListing, draft: GuestInvitationCreateDraft
  ) throws {
    let object = try root(response)
    guard let actions = object[actionKey] as? [String], actions.count <= 256,
      actions.allSatisfy({
        !$0.isEmpty && $0.utf8.count <= 1_024
          && !$0.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.union(.newlines).contains($0)
          })
      }), Set(actions.map { Data($0.utf8) }).count == actions.count
    else { throw CloudError.invalidResponse }
    guard
      actions.contains(where: {
        $0.utf8.elementsEqual("libre.graph/driveItem/permissions/create".utf8)
      }), listing.roles.contains(where: { $0.id.utf8.elementsEqual(draft.roleID.utf8) })
    else { throw GuestInvitationCreateError.notAllowed }
    let canonicalEmail = draft.email.lowercased()
    guard
      !listing.guests.contains(where: {
        $0.email.lowercased().utf8.elementsEqual(canonicalEmail.utf8)
      })
    else { throw GuestInvitationCreateError.alreadyInvited }
  }

  static func created(
    _ response: HTTPResponse, listing: GuestPermissionsListing, draft: GuestInvitationCreateDraft
  ) throws -> GuestPermission {
    let object = try root(response)
    guard let rows = object["value"] as? [[String: Any]], rows.count == 1 else {
      throw CloudError.invalidResponse
    }
    // Reuse the guest discriminator, role, identity and expiry checks without retaining
    // invitation metadata or treating an absent mutation collection as empty success.
    let converted: [String: Any] = [
      "value": rows, roleKey: listing.roles.map { ["id": $0.id, "displayName": $0.name] },
    ]
    let data = try JSONSerialization.data(withJSONObject: converted)
    let parsed = try GuestPermissionsParser.parse(HTTPResponse(status: 200, body: data))
    guard parsed.guests.count == 1, let permission = parsed.guests.first,
      permission.roles.count == 1,
      permission.roles[0].utf8.elementsEqual(draft.roleID.utf8),
      permission.email.utf8.elementsEqual(draft.email.lowercased().utf8),
      !listing.guests.contains(where: { $0.key == permission.key })
    else { throw CloudError.invalidResponse }
    if let expiry = draft.expirationDateTime {
      guard permission.expirationDateTime?.utf8.elementsEqual(expiry.utf8) == true else {
        throw CloudError.invalidResponse
      }
    }
    // With no requested expiry, preserve any valid server-applied expiry in the receipt.
    return permission
  }

  private static func root(_ response: HTTPResponse) throws -> [String: Any] {
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    try GuestPermissionsParser.checkNesting(response.body)
    do {
      guard let object = try JSONSerialization.jsonObject(with: response.body) as? [String: Any],
        object["@odata.nextLink"] == nil, object["@odata.deltaLink"] == nil,
        object["error"] == nil
      else { throw CloudError.invalidResponse }
      return object
    } catch { throw CloudError.invalidResponse }
  }
}
