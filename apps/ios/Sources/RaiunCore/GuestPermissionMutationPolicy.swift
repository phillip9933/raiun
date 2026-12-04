import Foundation

enum GuestPermissionMutationPolicy {
  static let maximumRequestBytes = 16 * 1_024

  static func validate(_ draft: GuestPermissionUpdateDraft, now: Date) throws {
    try syntax(draft)
    if let expiry = draft.expirationDateTime {
      guard let date = ISO8601DateFormatter().date(from: expiry), date > now else {
        throw GuestPermissionMutationError.invalidDraft
      }
    }
  }

  private static func syntax(_ draft: GuestPermissionUpdateDraft) throws {
    guard draft.roleID.utf8.count == 36,
      draft.roleID.range(
        of: "^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$",
        options: .regularExpression) != nil
    else { throw GuestPermissionMutationError.invalidDraft }
    if let expiry = draft.expirationDateTime {
      guard expiry.utf8.count == 20, expiry.hasSuffix("Z"),
        GuestPermissionsParser.validExpiry(expiry)
      else { throw GuestPermissionMutationError.invalidDraft }
    }
  }

  static func payload(_ draft: GuestPermissionUpdateDraft) throws -> Data {
    try syntax(draft)
    var object: [String: Any] = ["roles": [draft.roleID], "expirationDateTime": NSNull()]
    if let expiry = draft.expirationDateTime { object["expirationDateTime"] = expiry }
    let body = try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    guard body.count <= maximumRequestBytes else { throw GuestPermissionMutationError.invalidDraft }
    return body
  }

  static func endpoint(server: URL, driveID: String, itemID: String, permissionID: String) throws
    -> URL
  {
    let collection = try GuestPermissionsEndpoint(server: server, driveID: driveID, itemID: itemID)
    guard var parts = URLComponents(url: collection.url, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    parts.percentEncodedPath += "/" + (try GuestPermissionsEndpoint.segment(permissionID))
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    return url
  }

  static func request(
    server: URL, driveID: String, itemID: String, permissionID: String,
    draft: GuestPermissionUpdateDraft?, credential: AccessCredential
  ) throws -> URLRequest {
    var request = URLRequest(
      url: try endpoint(
        server: server, driveID: driveID, itemID: itemID, permissionID: permissionID))
    request.httpMethod = draft == nil ? "DELETE" : "PATCH"
    request.httpShouldHandleCookies = false
    if let draft {
      request.httpBody = try payload(draft)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    try admit(request, server: server)
    return request
  }

  static func admit(_ request: URLRequest, server: URL) throws {
    guard let method = request.httpMethod, ["PATCH", "DELETE"].contains(method),
      request.httpBodyStream == nil,
      let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let tail = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        .last,
      let permissionID = String(tail).removingPercentEncoding,
      try GuestPermissionsEndpoint.segment(permissionID) == String(tail)
    else { throw CloudError.invalidEndpoint }
    parts.percentEncodedPath = String(parts.percentEncodedPath.dropLast(tail.count + 1))
    var collection = request
    collection.url = parts.url
    collection.httpMethod = "GET"
    collection.httpBody = nil
    collection.setValue(nil, forHTTPHeaderField: "Content-Type")
    try GuestPermissionsEndpoint.admit(collection, server: server)
    if request.httpMethod == "DELETE" {
      guard request.httpBody == nil, request.value(forHTTPHeaderField: "Content-Type") == nil else {
        throw CloudError.invalidEndpoint
      }
      return
    }
    guard request.value(forHTTPHeaderField: "Content-Type") == "application/json",
      let body = request.httpBody, body.count <= maximumRequestBytes
    else { throw CloudError.invalidEndpoint }
    do {
      try GuestPermissionsParser.checkNesting(body)
      guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
        Set(object.keys) == ["roles", "expirationDateTime"],
        let roles = object["roles"] as? [String], roles.count == 1
      else { throw CloudError.invalidEndpoint }
      let expiry: String?
      if object["expirationDateTime"] is NSNull {
        expiry = nil
      } else if let value = object["expirationDateTime"] as? String {
        expiry = value
      } else {
        throw CloudError.invalidEndpoint
      }
      guard
        try payload(GuestPermissionUpdateDraft(roleID: roles[0], expirationDateTime: expiry))
          == body
      else {
        throw CloudError.invalidEndpoint
      }
    } catch { throw CloudError.invalidEndpoint }
  }
}
