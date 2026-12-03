import Foundation

/// Only this GET route admits encoded opaque IDs; ordinary DAV policy is unchanged.
struct GuestPermissionsEndpoint {
  let url: URL

  init(server: URL, driveID: String, itemID: String) throws {
    _ = try EndpointPolicy(server: server)
    guard var parts = URLComponents(url: server, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    let prefix = parts.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    parts.percentEncodedPath =
      (prefix.isEmpty ? "" : "/" + prefix)
      + "/graph/v1beta1/drives/" + (try Self.segment(driveID))
      + "/items/" + (try Self.segment(itemID)) + "/permissions"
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
    guard request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
      let url = request.url,
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == server.scheme?.lowercased(),
      parts.host?.lowercased() == server.host?.lowercased(),
      (parts.port ?? 443) == (server.port ?? 443), parts.user == nil, parts.password == nil,
      parts.query == nil, parts.fragment == nil
    else { throw CloudError.invalidEndpoint }
    let base = try GuestPermissionsEndpoint(server: server, driveID: "drive", itemID: "item")
    guard let baseParts = URLComponents(url: base.url, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    let expected = baseParts.percentEncodedPath.split(
      separator: "/", omittingEmptySubsequences: false)
    let actual = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
    guard actual.count == expected.count, actual.count >= 7,
      let drive = String(actual[actual.count - 4]).removingPercentEncoding,
      let item = String(actual[actual.count - 2]).removingPercentEncoding
    else { throw CloudError.invalidEndpoint }
    let canonical = try GuestPermissionsEndpoint(server: server, driveID: drive, itemID: item)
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
      request.value(forHTTPHeaderField: "Content-Type") == nil,
      request.value(forHTTPHeaderField: "Accept") == "application/json",
      request.value(forHTTPHeaderField: "Cache-Control") == "no-store",
      request.value(forHTTPHeaderField: "X-Requested-With") == "XMLHttpRequest",
      UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-ID") ?? "") != nil
    else { throw CloudError.invalidEndpoint }
    let headers: Set<String> = [
      "authorization", "accept", "cache-control", "x-requested-with", "x-request-id",
    ]
    guard
      request.allHTTPHeaderFields?.keys.allSatisfy({ headers.contains($0.lowercased()) }) == true
    else { throw CloudError.invalidEndpoint }
  }
}
