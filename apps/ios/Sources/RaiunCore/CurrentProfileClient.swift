import Foundation

/// Identity comes only from the authenticated OCS user endpoint, never a display label.
public struct AuthenticatedCurrentProfile: Sendable {
  public let server: URL
  public let userID: String
  public let displayName: String?

  /// Swift String equality merges some distinct Unicode spellings. Account ownership must not.
  public func hasSameIdentity(as other: Self) -> Bool {
    server.absoluteString.utf8.elementsEqual(other.server.absoluteString.utf8)
      && userID.utf8.elementsEqual(other.userID.utf8)
  }
}

/// One foreground authenticated read. The caller owns account/scene admission and persistence.
/// This reader does not replace credentials, rebind an account or establish a legacy owner.
public struct CurrentProfileClient: Sendable {
  static let maximumResponseBytes = 64 * 1_024
  private let server: URL
  private let transport: any HTTPTransport

  public init(server: URL, transport: any HTTPTransport = URLSessionTransport()) {
    self.server = server
    self.transport = transport
  }

  public func read(credential: AccessCredential) async throws -> AuthenticatedCurrentProfile {
    try Task.checkCancellation()
    try EndpointPolicy.validate(server)
    guard var components = URLComponents(url: server, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    // Match OIDC discovery's canonical installation root without changing opaque path spelling.
    while components.percentEncodedPath.hasSuffix("/") {
      components.percentEncodedPath.removeLast()
    }
    guard let canonicalServer = components.url else { throw CloudError.invalidEndpoint }
    let policy = try EndpointPolicy(server: canonicalServer)
    let base = canonicalServer.appendingPathComponent("ocs/v2.php/cloud/user")
    guard var endpoint = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    endpoint.queryItems = [URLQueryItem(name: "format", value: "json")]
    guard let url = endpoint.url else { throw CloudError.invalidEndpoint }
    try policy.sameOrigin(url, allowQuery: true)
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    let response: HTTPResponse
    do {
      response = try await transport.send(request, maximumResponseBytes: Self.maximumResponseBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    guard response.body.count <= Self.maximumResponseBytes else {
      throw CloudError.responseTooLarge
    }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil,
      response.url?.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) == true
    else { throw CloudError.invalidResponse }
    try Self.checkObjectKeys(response.body)
    let envelope: Envelope
    do { envelope = try JSONDecoder().decode(Envelope.self, from: response.body) } catch {
      throw CloudError.invalidResponse
    }
    let meta = envelope.ocs.meta
    guard [100, 200].contains(meta.statuscode) else {
      if [401, 403, 404, 405, 501].contains(meta.statuscode) {
        throw CloudError.http(meta.statuscode)
      }
      throw CloudError.invalidResponse
    }
    guard meta.status == nil || meta.status == "ok",
      let profile = envelope.ocs.data,
      !profile.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      profile.id.utf8.count <= 1_024,
      !profile.id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidResponse }
    let display = profile.displayName.flatMap { label -> String? in
      guard label.utf8.count <= 1_024, label.count <= 256,
        !label.unicodeScalars.contains(where: {
          CharacterSet.controlCharacters.union(.newlines).contains($0)
        })
      else { return nil }
      let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
    try Task.checkCancellation()
    return AuthenticatedCurrentProfile(
      server: canonicalServer, userID: profile.id, displayName: display)
  }

  private struct Envelope: Decodable {
    let ocs: OCS
    struct OCS: Decodable {
      let meta: Meta
      let data: Profile?
      enum CodingKeys: String, CodingKey { case meta, data }
      init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        meta = try values.decode(Meta.self, forKey: .meta)
        // An OCS denial can use an error-shaped data value; it must never become identity.
        if [100, 200].contains(meta.statuscode), meta.status == nil || meta.status == "ok" {
          data = try values.decodeIfPresent(Profile.self, forKey: .data)
        } else {
          data = nil
        }
      }
    }
    struct Meta: Decodable {
      let statuscode: Int
      let status: String?
    }
    struct Profile: Decodable {
      let id: String
      let displayName: String?
      enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display-name"
      }
      init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        displayName = try? values.decode(String.self, forKey: .displayName)
      }
    }
  }

  /// Decode keys before Foundation collapses repeated fields. JSONDecoder validates all syntax.
  /// The bounded precheck also rejects excessive nesting before allocating a decoder tree.
  private static func checkObjectKeys(_ body: Data) throws {
    struct Frame {
      let object: Bool
      var expectsKey: Bool
      var keys = Set<Data>()
    }
    guard String(data: body, encoding: .utf8) != nil else { throw CloudError.invalidResponse }
    let bytes = Array(body)
    var frames: [Frame] = []
    var index = 0
    while index < bytes.count {
      switch bytes[index] {
      case 34:
        let start = index
        index += 1
        while index < bytes.count && bytes[index] != 34 {
          index += bytes[index] == 92 ? 2 : 1
        }
        guard index < bytes.count else { throw CloudError.invalidResponse }
        if let top = frames.indices.last, frames[top].object, frames[top].expectsKey {
          let key: String
          do {
            guard
              let decoded = try JSONSerialization.jsonObject(
                with: Data(bytes[start...index]), options: .fragmentsAllowed) as? String
            else { throw CloudError.invalidResponse }
            key = decoded
          } catch { throw CloudError.invalidResponse }
          guard frames[top].keys.insert(Data(key.utf8)).inserted else {
            throw CloudError.invalidResponse
          }
          frames[top].expectsKey = false
        }
      case 123, 91:
        guard frames.count < 16 else { throw CloudError.invalidResponse }
        let object = bytes[index] == 123
        frames.append(Frame(object: object, expectsKey: object))
      case 125, 93:
        guard let last = frames.popLast(), last.object == (bytes[index] == 125) else {
          throw CloudError.invalidResponse
        }
      case 44:
        if let top = frames.indices.last, frames[top].object { frames[top].expectsKey = true }
      default: break
      }
      index += 1
    }
    guard frames.isEmpty else { throw CloudError.invalidResponse }
  }
}
