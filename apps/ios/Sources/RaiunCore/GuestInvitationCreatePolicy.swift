import Foundation

enum GuestInvitationCreatePolicy {
  static let maximumRequestBytes = 16 * 1_024

  static func validate(_ draft: GuestInvitationCreateDraft, now: Date) throws {
    try syntax(draft)
    if let expiry = draft.expirationDateTime {
      guard let date = ISO8601DateFormatter().date(from: expiry), date > now else {
        throw GuestInvitationCreateError.invalidDraft
      }
    }
  }

  private static func syntax(_ draft: GuestInvitationCreateDraft) throws {
    guard GuestPermissionsParser.validEmail(draft.email), draft.roleID.utf8.count == 36,
      draft.roleID.range(
        of: "^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$",
        options: .regularExpression) != nil
    else { throw GuestInvitationCreateError.invalidDraft }
    if let expiry = draft.expirationDateTime {
      // Canonical UTC seconds avoid silently changing a requested timezone or precision.
      guard expiry.utf8.count == 20, expiry.hasSuffix("Z"),
        GuestPermissionsParser.validExpiry(expiry)
      else { throw GuestInvitationCreateError.invalidDraft }
    }
  }

  static func payload(_ draft: GuestInvitationCreateDraft) throws -> Data {
    try syntax(draft)
    var object: [String: Any] = [
      "roles": [draft.roleID], "recipients": [["email": draft.email]],
    ]
    if let expiry = draft.expirationDateTime { object["expirationDateTime"] = expiry }
    let body = try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    guard body.count <= maximumRequestBytes else { throw GuestInvitationCreateError.invalidDraft }
    return body
  }

  static func endpoint(server: URL, driveID: String, itemID: String) throws -> URL {
    let metadata = try GuestPermissionsEndpoint(server: server, driveID: driveID, itemID: itemID)
    guard var parts = URLComponents(url: metadata.url, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    parts.percentEncodedPath =
      String(parts.percentEncodedPath.dropLast("permissions".count)) + "invite"
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    return url
  }

  static func request(
    server: URL, driveID: String, itemID: String, draft: GuestInvitationCreateDraft,
    credential: AccessCredential
  ) throws -> URLRequest {
    var request = URLRequest(url: try endpoint(server: server, driveID: driveID, itemID: itemID))
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.httpBody = try payload(draft)
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    try admit(request, server: server)
    return request
  }

  static func admit(_ request: URLRequest, server: URL) throws {
    guard request.httpMethod == "POST", request.httpBodyStream == nil,
      request.value(forHTTPHeaderField: "Content-Type") == "application/json",
      let body = request.httpBody, body.count <= maximumRequestBytes,
      let url = request.url,
      var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.percentEncodedPath.hasSuffix("/invite")
    else { throw CloudError.invalidEndpoint }
    // Delegate the exact installation/origin/opaque-ID/header rules to the unchanged GET policy.
    parts.percentEncodedPath =
      String(parts.percentEncodedPath.dropLast("invite".count)) + "permissions"
    var metadata = request
    metadata.url = parts.url
    metadata.httpMethod = "GET"
    metadata.httpBody = nil
    metadata.setValue(nil, forHTTPHeaderField: "Content-Type")
    try GuestPermissionsEndpoint.admit(metadata, server: server)
    do {
      try GuestPermissionsParser.checkNesting(body)
      guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
        Set(object.keys).isSubset(of: ["roles", "recipients", "expirationDateTime"]),
        let roles = object["roles"] as? [String], roles.count == 1,
        let recipients = object["recipients"] as? [[String: Any]], recipients.count == 1,
        Set(recipients[0].keys) == ["email"], let email = recipients[0]["email"] as? String
      else { throw CloudError.invalidEndpoint }
      let expiry: String?
      if let value = object["expirationDateTime"] {
        guard let text = value as? String else { throw CloudError.invalidEndpoint }
        expiry = text
      } else {
        expiry = nil
      }
      let draft = GuestInvitationCreateDraft(
        email: email, roleID: roles[0], expirationDateTime: expiry)
      // Exact canonical bytes also refuse duplicate JSON keys and alternate payload shapes.
      guard try payload(draft) == body else { throw CloudError.invalidEndpoint }
    } catch { throw CloudError.invalidEndpoint }
  }
}
