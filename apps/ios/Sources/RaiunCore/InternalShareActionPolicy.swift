import Foundation

/// Only internal OCS grants. Public-link fields and generic DAV mutations remain
/// outside this boundary; opaque share IDs occupy exactly one encoded segment.
enum InternalShareActionPolicy {
  static let route = "ocs/v2.php/apps/files_sharing/api/v1/shares"
  private static let characters = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

  static func request(
    server: URL, shareID: String? = nil, fields: [String: String]? = nil,
    credential: AccessCredential
  ) throws -> URLRequest {
    try request(
      server: server, method: shareID == nil ? "POST" : "DELETE", shareID: shareID,
      body: fields.map(form), credential: credential)
  }

  static func updateRequest(
    server: URL, shareID: String, permissions: Int, credential: AccessCredential
  ) throws -> URLRequest {
    try request(
      server: server, method: "PUT", shareID: shareID,
      body: Data("permissions=\(permissions)".utf8), credential: credential)
  }

  private static func request(
    server: URL, method: String, shareID: String?, body: Data?, credential: AccessCredential
  ) throws -> URLRequest {
    _ = try EndpointPolicy(server: server)
    guard
      var parts = URLComponents(
        url: server.appendingPathComponent(route), resolvingAgainstBaseURL: false)
    else { throw CloudError.invalidEndpoint }
    if let shareID {
      parts.percentEncodedPath += "/" + (try InternalSharePolicy.encodedID(shareID))
    }
    parts.percentEncodedQuery = "format=json"
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.httpBody = body
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    if body != nil {
      request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    }
    try admit(request, server: server)
    return request
  }

  static func admit(_ request: URLRequest, server: URL) throws {
    _ = try EndpointPolicy(server: server)
    guard let url = request.url,
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == "https", parts.host?.lowercased() == server.host?.lowercased(),
      (parts.port ?? 443) == (server.port ?? 443), parts.user == nil, parts.password == nil,
      parts.fragment == nil, parts.percentEncodedQuery == "format=json",
      request.httpBodyStream == nil, !request.httpShouldHandleCookies,
      request.value(forHTTPHeaderField: "Accept") == "application/json",
      request.value(forHTTPHeaderField: "OCS-APIRequest") == "true",
      request.value(forHTTPHeaderField: "Cache-Control") == "no-store",
      request.value(forHTTPHeaderField: "X-Requested-With") == "XMLHttpRequest",
      UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-ID") ?? "") != nil,
      let authorization = request.value(forHTTPHeaderField: "Authorization"),
      authorization.hasPrefix("Bearer ") || authorization.hasPrefix("Basic "),
      authorization.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }),
      authorization.split(separator: " ", omittingEmptySubsequences: false).count == 2,
      authorization.split(separator: " ").count == 2,
      let base = URLComponents(
        url: server.appendingPathComponent(route),
        resolvingAgainstBaseURL: false)?.percentEncodedPath
    else { throw CloudError.invalidEndpoint }
    let headers: Set<String> = [
      "authorization", "ocs-apirequest", "accept", "cache-control",
      "x-requested-with", "x-request-id", "content-type",
    ]
    guard
      request.allHTTPHeaderFields?.keys.allSatisfy({ headers.contains($0.lowercased()) }) == true
    else { throw CloudError.invalidEndpoint }
    if request.httpMethod == "POST" {
      guard parts.percentEncodedPath.utf8.elementsEqual(base.utf8),
        request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded",
        let body = request.httpBody, body.count <= 32 * 1_024,
        let source = String(data: body, encoding: .utf8)
      else { throw CloudError.invalidEndpoint }
      try admitForm(source, body: body)
    } else if request.httpMethod == "DELETE" || request.httpMethod == "PUT" {
      try admitSharePath(parts.percentEncodedPath, base: base)
      if request.httpMethod == "PUT" {
        try admitPermissionsUpdate(request)
        return
      }
      guard request.httpBody == nil, request.value(forHTTPHeaderField: "Content-Type") == nil
      else { throw CloudError.invalidEndpoint }
    } else {
      throw CloudError.invalidEndpoint
    }
  }

  private static func admitSharePath(_ path: String, base: String) throws {
    let prefix = base + "/"
    guard path.utf8.starts(with: prefix.utf8) else { throw CloudError.invalidEndpoint }
    let encoded = String(path.dropFirst(prefix.count))
    guard !encoded.contains("/"), let decoded = encoded.removingPercentEncoding,
      let canonical = try? InternalSharePolicy.encodedID(decoded),
      canonical.utf8.elementsEqual(encoded.utf8)
    else { throw CloudError.invalidEndpoint }
  }

  private static func admitPermissionsUpdate(_ request: URLRequest) throws {
    let prefix = "permissions="
    guard request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded",
      let body = request.httpBody, body.count <= prefix.utf8.count + 2,
      let source = String(data: body, encoding: .utf8), source.hasPrefix(prefix),
      let permissions = Int(source.dropFirst(prefix.count)),
      InternalSharePolicy.permissions(permissions, folder: true),
      body == Data("\(prefix)\(permissions)".utf8)
    else { throw CloudError.invalidEndpoint }
  }

  private static func admitForm(_ source: String, body: Data) throws {
    var fields: [String: String] = [:]
    for pair in source.split(separator: "&", omittingEmptySubsequences: false) {
      let parts = pair.split(separator: "=", omittingEmptySubsequences: false)
      guard parts.count == 2, let key = String(parts[0]).removingPercentEncoding,
        let value = String(parts[1]).removingPercentEncoding, fields[key] == nil
      else { throw CloudError.invalidEndpoint }
      fields[key] = value
    }
    guard form(fields) == body,
      Set(fields.keys) == ["space", "shareType", "shareWith", "permissions"],
      ["0", "1"].contains(fields["shareType"] ?? ""),
      let resource = fields["space"], InternalSharePolicy.text(resource),
      let recipient = fields["shareWith"], InternalSharePolicy.text(recipient),
      let permission = fields["permissions"], let bits = Int(permission),
      String(bits) == permission,
      InternalSharePolicy.permissions(bits, folder: true)
    else { throw CloudError.invalidEndpoint }
  }

  static func form(_ fields: [String: String]) -> Data {
    Data(
      fields.keys.sorted().map {
        $0.addingPercentEncoding(withAllowedCharacters: characters)! + "="
          + fields[$0]!.addingPercentEncoding(withAllowedCharacters: characters)!
      }.joined(separator: "&").utf8)
  }
}
