import Foundation

/// The project root permissions collection and its single-role update route.
struct SpaceMembersEndpoint {
  private static let customRoleID = "63e64e19-8d43-42ec-a738-2b6af2610efa"
  let url: URL

  init(server: URL, driveID: String, permissionID: String? = nil) throws {
    _ = try EndpointPolicy(server: server)
    guard var parts = URLComponents(url: server, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    let prefix = parts.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    parts.percentEncodedPath =
      (prefix.isEmpty ? "" : "/" + prefix)
      + "/graph/v1beta1/drives/" + (try Self.segment(driveID))
      + "/root/permissions"
    if let permissionID {
      try Self.requireUpdateID(driveID)
      try Self.requireUpdateID(permissionID)
      parts.percentEncodedPath += "/" + (try Self.segment(permissionID))
    }
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    self.url = url
  }

  static func segment(_ value: String) throws -> String {
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      value.utf8.count <= 4_096, !value.contains("\\"),
      !value.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
        $0.isEmpty || $0 == "." || $0 == ".."
      }),
      !value.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.union(.newlines).contains($0)
      })
    else { throw CloudError.invalidEndpoint }
    // Encode bytes, not a path. A literal percent sign must survive one server decode.
    return value.utf8.map { byte in
      switch byte {
      case 65...90, 97...122, 48...57, 45, 46, 95, 126: String(UnicodeScalar(byte))
      default: String(format: "%%%02X", byte)
      }
    }.joined()
  }

  static func admit(_ request: URLRequest, server: URL) throws {
    _ = try EndpointPolicy(server: server)
    guard let method = request.httpMethod, method == "GET" || method == "PATCH",
      request.httpBodyStream == nil, let url = request.url,
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == server.scheme?.lowercased(),
      parts.host?.lowercased() == server.host?.lowercased(),
      (parts.port ?? 443) == (server.port ?? 443), parts.user == nil, parts.password == nil,
      parts.query == nil, parts.fragment == nil
    else { throw CloudError.invalidEndpoint }
    let base = try SpaceMembersEndpoint(server: server, driveID: "drive")
    guard let baseParts = URLComponents(url: base.url, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    let expected = baseParts.percentEncodedPath.split(
      separator: "/", omittingEmptySubsequences: false)
    let actual = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
    let isUpdate = method == "PATCH"
    guard actual.count == expected.count + (isUpdate ? 1 : 0), expected.count >= 6,
      let drive = String(actual[expected.count - 3]).removingPercentEncoding
    else { throw CloudError.invalidEndpoint }
    let permissionID: String?
    if isUpdate {
      guard let final = actual.last, let decoded = String(final).removingPercentEncoding,
        request.value(forHTTPHeaderField: "Content-Type") == "application/json",
        let body = request.httpBody, body.count <= 2_048,
        let payload = try? JSONDecoder().decode(RolePayload.self, from: body),
        payload.roles.count == 1, let role = payload.roles.first,
        try Self.roleBody(role) == body
      else { throw CloudError.invalidEndpoint }
      permissionID = decoded
    } else {
      guard request.httpBody == nil, request.value(forHTTPHeaderField: "Content-Type") == nil
      else { throw CloudError.invalidEndpoint }
      permissionID = nil
    }
    let canonical = try SpaceMembersEndpoint(
      server: server, driveID: drive, permissionID: permissionID)
    guard url.absoluteString.utf8.elementsEqual(canonical.url.absoluteString.utf8) else {
      throw CloudError.invalidEndpoint
    }
    let authorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
    guard authorization.hasPrefix("Bearer ") || authorization.hasPrefix("Basic "),
      authorization.utf8.count <= 65_536,
      authorization.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }),
      authorization.split(separator: " ", omittingEmptySubsequences: false).count == 2,
      authorization.split(separator: " ").count == 2,
      !request.httpShouldHandleCookies,
      request.value(forHTTPHeaderField: "Accept") == "application/json",
      request.value(forHTTPHeaderField: "Cache-Control") == "no-store",
      request.value(forHTTPHeaderField: "X-Requested-With") == "XMLHttpRequest",
      UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-ID") ?? "") != nil
    else { throw CloudError.invalidEndpoint }
    var headers: Set<String> = [
      "authorization", "accept", "cache-control", "x-requested-with", "x-request-id",
    ]
    if isUpdate { headers.insert("content-type") }
    guard
      request.allHTTPHeaderFields?.keys.allSatisfy({ headers.contains($0.lowercased()) }) == true
    else { throw CloudError.invalidEndpoint }
  }

  static func roleBody(_ role: String) throws -> Data {
    guard SpaceMembersParser.validText(role, maximum: 256),
      !role.utf8.elementsEqual(customRoleID.utf8)
    else { throw CloudError.invalidEndpoint }
    return try JSONEncoder().encode(RolePayload(roles: [role]))
  }

  private struct RolePayload: Codable {
    let roles: [String]
  }

  // The handler unescapes a route parameter. Keep mutation identifiers free of
  // path separators and literal escapes while preserving Reva's storage syntax.
  private static func requireUpdateID(_ value: String) throws {
    guard (1...4_096).contains(value.utf8.count), value != ".", value != "..",
      value.utf8.allSatisfy({ byte in
        switch byte {
        case 65...90, 97...122, 48...57, 45, 46, 95, 126, 36, 33, 58: true
        default: false
        }
      })
    else { throw CloudError.invalidEndpoint }
  }
}
