import Foundation

enum ServerNotificationDismissalPolicy {
  static let maximumIDs = 10_000
  static let maximumRequestBytes = 256 * 1_024
  static let maximumResponseBytes = 16 * 1_024

  static func endpoint(server: URL) throws -> URL {
    let policy = try EndpointPolicy(server: server)
    let url = server.appendingPathComponent("ocs/v2.php/apps/notifications/api/v1/notifications")
    try policy.sameOrigin(url)
    return url
  }

  static func payload(_ ids: [String]) throws -> Data {
    guard !ids.isEmpty, ids.count <= maximumIDs,
      ids.allSatisfy({
        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 1_024
          && !$0.utf8.elementsEqual("deprovision".utf8)
          && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      }), ids.reduce(0, { $0 + $1.utf8.count }) <= maximumRequestBytes,
      Set(ids.map { Data($0.utf8) }).count == ids.count
    else { throw ServerNotificationDismissalError.invalidSelection }
    let body = try JSONSerialization.data(withJSONObject: ["ids": ids], options: .sortedKeys)
    guard body.count <= maximumRequestBytes else {
      throw ServerNotificationDismissalError.invalidSelection
    }
    return body
  }

  static func request(server: URL, ids: [String], credential: AccessCredential) throws -> URLRequest
  {
    var request = URLRequest(url: try endpoint(server: server))
    request.httpMethod = "DELETE"
    request.httpShouldHandleCookies = false
    request.httpBody = try payload(ids)
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    try admit(request, server: server)
    return request
  }

  static func admit(_ request: URLRequest, server: URL) throws {
    let endpoint = try endpoint(server: server)
    guard request.httpMethod == "DELETE", request.httpBodyStream == nil,
      request.url?.absoluteString.utf8.elementsEqual(endpoint.absoluteString.utf8) == true,
      !request.httpShouldHandleCookies, let body = request.httpBody,
      body.count <= maximumRequestBytes,
      request.value(forHTTPHeaderField: "OCS-APIRequest") == "true",
      request.value(forHTTPHeaderField: "Accept") == "application/json",
      request.value(forHTTPHeaderField: "Content-Type") == "application/json",
      request.value(forHTTPHeaderField: "Cache-Control") == "no-store",
      UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-ID") ?? "") != nil
    else { throw CloudError.invalidEndpoint }
    let authorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
    let pieces = authorization.split(separator: " ", omittingEmptySubsequences: false)
    guard pieces.count == 2, !pieces[1].isEmpty,
      ["Bearer", "Basic"].contains(String(pieces[0])), authorization.utf8.count <= 65_536,
      authorization.utf8.allSatisfy({ $0 >= 32 && $0 < 127 })
    else { throw CloudError.invalidEndpoint }
    let headers: Set<String> = [
      "authorization", "ocs-apirequest", "accept", "content-type", "cache-control", "x-request-id",
    ]
    guard
      request.allHTTPHeaderFields?.keys.allSatisfy({ headers.contains($0.lowercased()) }) == true
    else {
      throw CloudError.invalidEndpoint
    }
    do {
      try shallowJSON(body)
      let decoded = try JSONDecoder().decode(Payload.self, from: body)
      // Canonical equality also refuses duplicate/unknown keys or alternate ID types.
      guard try payload(decoded.ids) == body else { throw CloudError.invalidEndpoint }
    } catch { throw CloudError.invalidEndpoint }
  }

  private struct Payload: Decodable { let ids: [String] }

  // The only valid shape is one object with one array of strings. Refuse deep
  // unknown JSON before the decoder allocates its tree.
  private static func shallowJSON(_ body: Data) throws {
    var quoted = false
    var escaped = false
    var depth = 0
    for byte in body {
      if quoted {
        if escaped {
          escaped = false
        } else if byte == 92 {
          escaped = true
        } else if byte == 34 {
          quoted = false
        }
      } else if byte == 34 {
        quoted = true
      } else if byte == 123 || byte == 91 {
        depth += 1
        guard depth <= 2 else { throw CloudError.invalidEndpoint }
      } else if byte == 125 || byte == 93 {
        depth -= 1
        guard depth >= 0 else { throw CloudError.invalidEndpoint }
      }
    }
  }
}
