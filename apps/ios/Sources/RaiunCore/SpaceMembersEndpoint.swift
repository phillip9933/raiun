import Foundation

/// The project root permissions collection, single-role update, and ordinary invite routes.
struct SpaceMembersEndpoint {
  private static let customRoleID = "63e64e19-8d43-42ec-a738-2b6af2610efa"
  let url: URL

  init(server: URL, driveID: String, permissionID: String? = nil, invite: Bool = false) throws {
    _ = try EndpointPolicy(server: server)
    guard var parts = URLComponents(url: server, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    let prefix = parts.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    parts.percentEncodedPath =
      (prefix.isEmpty ? "" : "/" + prefix)
      + "/graph/v1beta1/drives/" + (try Self.segment(driveID))
      + (invite ? "/root/invite" : "/root/permissions")
    if invite {
      guard permissionID == nil else { throw CloudError.invalidEndpoint }
      try Self.requireUpdateID(driveID)
    }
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
    let policy = try EndpointPolicy(server: server)
    guard let method = request.httpMethod, ["GET", "PATCH", "POST", "DELETE"].contains(method),
      request.httpBodyStream == nil, let url = request.url,
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == server.scheme?.lowercased(),
      parts.host?.lowercased() == server.host?.lowercased(),
      (parts.port ?? 443) == (server.port ?? 443), parts.user == nil, parts.password == nil,
      parts.query == nil, parts.fragment == nil
    else { throw CloudError.invalidEndpoint }
    let isInvite = method == "POST"
    let isRemoval = method == "DELETE"
    if isRemoval { try policy.sameOrigin(url) }
    let base = try SpaceMembersEndpoint(server: server, driveID: "drive", invite: isInvite)
    guard let baseParts = URLComponents(url: base.url, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    let expected = baseParts.percentEncodedPath.split(
      separator: "/", omittingEmptySubsequences: false)
    let actual = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
    let isUpdate = method == "PATCH"
    let targetsGrant = isUpdate || isRemoval
    guard actual.count == expected.count + (targetsGrant ? 1 : 0), expected.count >= 6,
      let drive = String(actual[expected.count - 3]).removingPercentEncoding
    else { throw CloudError.invalidEndpoint }
    let permissionID: String?
    if targetsGrant {
      guard let final = actual.last, let decoded = String(final).removingPercentEncoding else {
        throw CloudError.invalidEndpoint
      }
      permissionID = decoded
    } else {
      permissionID = nil
    }
    if isUpdate {
      guard request.value(forHTTPHeaderField: "Content-Type") == "application/json",
        let body = request.httpBody, body.count <= 2_048,
        let payload = try? JSONDecoder().decode(RolePayload.self, from: body),
        payload.roles.count == 1, let role = payload.roles.first,
        try Self.roleBody(role) == body
      else { throw CloudError.invalidEndpoint }
    } else if isInvite {
      guard request.value(forHTTPHeaderField: "Content-Type") == "application/json",
        let body = request.httpBody, body.count <= 32_768,
        let payload = try? JSONDecoder().decode(InvitePayload.self, from: body),
        payload.roles.count == 1, let role = payload.roles.first,
        payload.recipients.count == 1, let recipient = payload.recipients.first,
        let kind = Self.inviteKind(recipient.type),
        try Self.inviteBody(role: role, id: recipient.objectId, kind: kind) == body
      else { throw CloudError.invalidEndpoint }
    } else {
      guard request.httpBody == nil, request.value(forHTTPHeaderField: "Content-Type") == nil
      else { throw CloudError.invalidEndpoint }
    }
    let canonical = try SpaceMembersEndpoint(
      server: server, driveID: drive, permissionID: permissionID, invite: isInvite)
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
    if isUpdate || isInvite { headers.insert("content-type") }
    guard
      request.allHTTPHeaderFields?.keys.allSatisfy({ headers.contains($0.lowercased()) }) == true
    else { throw CloudError.invalidEndpoint }
  }

  static func roleBody(_ role: String) throws -> Data {
    try validateRole(role)
    return try JSONEncoder().encode(RolePayload(roles: [role]))
  }

  static func inviteBody(role: String, id: String, kind: SpaceMember.Kind) throws -> Data {
    try validateRole(role)
    guard SpaceMembersParser.validText(id, maximum: 4_096) else {
      throw CloudError.invalidEndpoint
    }
    let type =
      switch kind {
      case .user: "user"
      case .group: "group"
      }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(
      InvitePayload(roles: [role], recipients: [.init(objectId: id, type: type)]))
  }

  private static func inviteKind(_ type: String) -> SpaceMember.Kind? {
    switch type {
    case "user": .user
    case "group": .group
    default: nil
    }
  }

  private static func validateRole(_ role: String) throws {
    guard SpaceMembersParser.validText(role, maximum: 256),
      !role.utf8.elementsEqual(customRoleID.utf8)
    else { throw CloudError.invalidEndpoint }
  }

  private struct RolePayload: Codable {
    let roles: [String]
  }

  private struct InvitePayload: Codable {
    struct Recipient: Codable {
      let objectId: String
      let type: String

      enum CodingKeys: String, CodingKey {
        case objectId
        case type = "@libre.graph.recipient.type"
      }
    }

    let roles: [String]
    let recipients: [Recipient]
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
