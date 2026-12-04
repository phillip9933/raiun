import CoreFoundation
import Foundation
import UniformTypeIdentifiers

struct ServerDocumentAppEndpoints: Equatable, Sendable {
  let list: URL
  let open: URL

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.list.absoluteString.utf8.elementsEqual(rhs.list.absoluteString.utf8)
      && lhs.open.absoluteString.utf8.elementsEqual(rhs.open.absoluteString.utf8)
  }
}

enum ServerDocumentAppWire {
  static let maximumRegistryBytes = 2 * 1_024 * 1_024
  static let maximumLaunchBytes = 32 * 1_024
  private static let unreserved = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

  static func endpoints(_ response: HTTPResponse, server: URL) throws -> ServerDocumentAppEndpoints
  {
    let envelope = try ItemSharingParser.envelope(
      response, maximumBytes: ItemSharingClient.maximumCapabilityBytes)
    guard let data = envelope["data"] as? [String: Any],
      let capabilities = data["capabilities"] as? [String: Any]
    else { throw CloudError.invalidResponse }
    guard let files = capabilities["files"] else { throw ServerDocumentAppError.unsupported }
    guard let attributes = files as? [String: Any] else { throw CloudError.invalidResponse }
    guard let providerRows = attributes["app_providers"], !(providerRows is NSNull) else {
      throw ServerDocumentAppError.unsupported
    }
    guard let rows = providerRows as? [[String: Any]], rows.count <= 16 else {
      throw CloudError.invalidResponse
    }
    let enabled = try rows.filter { row in
      guard let raw = row["enabled"] as? NSNumber, CFGetTypeID(raw) == CFBooleanGetTypeID()
      else { throw CloudError.invalidResponse }
      return raw.boolValue
    }
    guard !enabled.isEmpty else { throw ServerDocumentAppError.unsupported }
    guard enabled.count == 1, let apps = enabled.first?["apps_url"] as? String,
      let open = enabled.first?["open_web_url"] as? String
    else { throw CloudError.invalidResponse }
    let policy = try EndpointPolicy(server: server)
    return ServerDocumentAppEndpoints(
      list: try endpoint(apps, path: "app/list", policy: policy),
      open: try endpoint(open, path: "app/open-with-web", policy: policy))
  }

  static func choices(_ response: HTTPResponse, filename: String) throws -> [ServerDocumentApp] {
    let registry: Registry
    do { registry = try JSONDecoder().decode(Registry.self, from: response.body) } catch {
      throw CloudError.invalidResponse
    }
    guard registry.rows.count <= 1_000 else { throw CloudError.invalidResponse }
    let suffix = (filename as NSString).pathExtension.lowercased()
    let localType = UTType(filenameExtension: suffix)?.preferredMIMEType?.lowercased()
    var mediaTypes = Set<String>()
    var matching: [ServerDocumentApp] = []
    var total = 0
    for row in registry.rows {
      try Task.checkCancellation()
      let mediaType = row.mediaType.lowercased()
      guard mediaType.utf8.count <= 255,
        mediaType.range(
          of: "^[a-z0-9!#$&^_.+\\-]+/[a-z0-9!#$&^_.+\\-]+$", options: .regularExpression)
          != nil,
        mediaTypes.insert(mediaType).inserted, row.providers.count <= 100
      else { throw CloudError.invalidResponse }
      total += row.providers.count
      guard total <= 5_000 else { throw CloudError.invalidResponse }
      let registeredSuffix = row.fileExtension?.lowercased()
      if let candidate = registeredSuffix {
        guard candidate.utf8.count <= 32,
          candidate.range(of: "^\\.?[a-z0-9][a-z0-9_+-]*$", options: .regularExpression) != nil
        else { throw CloudError.invalidResponse }
      }
      let names = row.providers.map(\.name)
      guard names.allSatisfy({ validLabel($0, maximum: 1_024) }),
        Set(names.map { Data($0.utf8) }).count == names.count
      else { throw CloudError.invalidResponse }
      if let preferred = row.defaultApplication, !preferred.isEmpty {
        guard validLabel(preferred, maximum: 1_024) else { throw CloudError.invalidResponse }
      }
      let extensionMatches =
        !suffix.isEmpty && (registeredSuffix == suffix || registeredSuffix == "." + suffix)
      guard mediaType == localType || (localType == nil && extensionMatches) else { continue }
      matching.append(
        contentsOf: names.map { name in
          ServerDocumentApp(
            name: name, mediaType: mediaType,
            isDefault: row.defaultApplication?.utf8.elementsEqual(name.utf8) == true)
        })
    }
    if Set(matching.map(\.mediaType)).count > 1 { throw CloudError.invalidResponse }
    return matching
  }

  static func browserURL(_ response: HTTPResponse, server: URL) throws -> URL {
    guard let body = try? JSONDecoder().decode(Launch.self, from: response.body) else {
      throw CloudError.invalidResponse
    }
    let policy = try EndpointPolicy(server: server)
    let url = try resolve(body.uri, server: server)
    guard var validation = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    validation.fragment = nil
    guard let address = validation.url else { throw CloudError.invalidEndpoint }
    try policy.sameOrigin(address, allowQuery: true)
    let root = server.cloudPathSegments
    let candidate = address.cloudPathSegments
    guard candidate.count >= root.count,
      zip(root, candidate).allSatisfy({ pair in pair.0.utf8.elementsEqual(pair.1.utf8) })
    else { throw CloudError.invalidEndpoint }
    return url
  }

  static func openBody(id: String, app: String) throws -> Data {
    guard let fileID = id.addingPercentEncoding(withAllowedCharacters: unreserved),
      let application = app.addingPercentEncoding(withAllowedCharacters: unreserved)
    else { throw CloudError.invalidResponse }
    return Data("file_id=\(fileID)&app_name=\(application)".utf8)
  }

  static func validLabel(_ value: String, maximum: Int) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= maximum
      && !value.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.union(.newlines).contains($0)
      })
  }

  private static func endpoint(_ value: String, path: String, policy: EndpointPolicy) throws -> URL
  {
    let url = try resolve(value, server: policy.server)
    try policy.sameOrigin(url)
    let expected = policy.server.appendingPathComponent(path)
    guard
      let actualPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
      let expectedPath = URLComponents(url: expected, resolvingAgainstBaseURL: false)?
        .percentEncodedPath,
      actualPath.utf8.elementsEqual(expectedPath.utf8)
    else { throw CloudError.invalidEndpoint }
    return url
  }

  private static func resolve(_ value: String, server: URL) throws -> URL {
    guard validLabel(value, maximum: 8_192), !value.hasPrefix("//"), !value.contains("\\"),
      value == value.trimmingCharacters(in: .whitespacesAndNewlines),
      let supplied = URLComponents(string: value),
      var pathOnly = URLComponents(url: server, resolvingAgainstBaseURL: false),
      let base = URL(
        string: server.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"),
      let url = URL(string: value, relativeTo: base)?.absoluteURL
    else { throw CloudError.invalidEndpoint }
    let path = supplied.percentEncodedPath
    pathOnly.percentEncodedPath = path.hasPrefix("/") ? path : "/" + path
    guard let unresolvedPath = pathOnly.url else { throw CloudError.invalidEndpoint }
    try EndpointPolicy.validate(unresolvedPath)
    return url
  }

  private struct Registry: Decodable {
    let rows: [MediaEntry]
    enum CodingKeys: String, CodingKey { case rows = "mime-types" }
  }

  private struct MediaEntry: Decodable {
    struct Provider: Decodable { let name: String }
    let mediaType: String
    let fileExtension: String?
    let defaultApplication: String?
    let providers: [Provider]
    enum CodingKeys: String, CodingKey {
      case mediaType = "mime_type"
      case fileExtension = "ext"
      case defaultApplication = "default_application"
      case providers = "app_providers"
    }
  }

  private struct Launch: Decodable { let uri: String }
}
