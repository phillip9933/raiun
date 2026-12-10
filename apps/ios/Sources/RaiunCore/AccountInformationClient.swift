import Foundation

public struct AccountInformation: Sendable {
  public struct Quota: Equatable, Sendable {
    public let used: Int64
    public let total: Int64
  }

  public let username: String
  public let displayName: String?
  public let email: String?
  public let groups: [String]
  public let quota: Quota?
}

/// An authenticated, foreground-only read of the current server's Graph profile.
public struct AccountInformationClient: Sendable {
  static let maximumResponseBytes = 1_024 * 1_024
  private let server: URL
  private let transport: any HTTPTransport

  public init(server: URL, transport: any HTTPTransport = URLSessionTransport()) {
    self.server = server
    self.transport = transport
  }

  public func read(credential: AccessCredential) async throws -> AccountInformation {
    try Task.checkCancellation()
    let policy = try EndpointPolicy(server: server)
    let base = server.appendingPathComponent("graph/v1.0/me")
    guard var endpoint = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    endpoint.queryItems = [URLQueryItem(name: "$expand", value: "memberOf")]
    guard let url = endpoint.url else { throw CloudError.invalidEndpoint }
    try policy.sameOrigin(url, allowQuery: true)
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let result: HTTPResponse
    do {
      result = try await transport.send(request, maximumResponseBytes: Self.maximumResponseBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    guard result.body.count <= Self.maximumResponseBytes else { throw CloudError.responseTooLarge }
    guard result.status == 200 else { throw CloudError.http(result.status) }
    guard result.contentRange == nil,
      result.url?.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) == true
    else { throw CloudError.invalidResponse }
    return try Self.decode(result.body)
  }

  /// The bytes are transient input for a separately bounded still-image decoder.
  public func readPhoto(
    credential: AccessCredential, authority: @Sendable () async throws -> Void = {}
  ) async throws -> Data? {
    try Task.checkCancellation()
    try await authority()
    let policy = try EndpointPolicy(server: server)
    let url = server.appendingPathComponent("graph/v1.0/me/photo/$value")
    try policy.sameOrigin(url)
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("image/jpeg, image/png", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    try await authority()
    let response: HTTPResponse
    do {
      response = try await transport.send(
        request, maximumResponseBytes: AccountInformationPhotoPolicy.maximumBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch { throw CloudError.network }
    try Task.checkCancellation()
    try await authority()
    guard response.body.count <= AccountInformationPhotoPolicy.maximumBytes else {
      throw CloudError.responseTooLarge
    }
    guard response.contentRange == nil,
      response.url?.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) == true
    else { throw CloudError.invalidResponse }
    if response.status == 404 { return nil }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard !response.body.isEmpty else { throw CloudError.invalidResponse }
    return response.body
  }

  private static func decode(_ data: Data) throws -> AccountInformation {
    let profile: Profile
    do { profile = try JSONDecoder().decode(Profile.self, from: data) } catch {
      throw CloudError.invalidResponse
    }
    guard profile.next == nil, profile.memberNext == nil,
      let username = label(profile.onPremisesSamAccountName) ?? label(profile.id),
      (profile.memberOf?.count ?? 0) <= 512
    else { throw CloudError.invalidResponse }
    let groups = (profile.memberOf ?? []).compactMap { label($0.displayName) }
    let quota: AccountInformation.Quota?
    if let used = profile.drive?.quota?.used, let total = profile.drive?.quota?.total,
      used >= 0, total > 0
    {
      quota = .init(used: used, total: total)
    } else {
      quota = nil
    }
    try Task.checkCancellation()
    return AccountInformation(
      username: username, displayName: label(profile.displayName), email: label(profile.mail),
      groups: groups, quota: quota)
  }

  private static func label(_ value: String?) -> String? {
    guard let value, value.utf8.count <= 1_024, value.count <= 256,
      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private struct Profile: Decodable {
    let id: String?
    let onPremisesSamAccountName: String?
    let displayName: String?
    let mail: String?
    let memberOf: [Group]?
    let drive: Drive?
    let next: String?
    let memberNext: String?

    enum CodingKeys: String, CodingKey {
      case id, onPremisesSamAccountName, displayName, mail, memberOf, drive
      case next = "@odata.nextLink"
      case memberNext = "memberOf@odata.nextLink"
    }

    struct Group: Decodable { let displayName: String? }
    struct Drive: Decodable {
      let quota: Quota?
      struct Quota: Decodable {
        let used: Int64?
        let total: Int64?

        enum CodingKeys: String, CodingKey { case used, total }
        init(from decoder: any Decoder) throws {
          let fields = try decoder.container(keyedBy: CodingKeys.self)
          // The Android adapter accepts JSON integers and decimal integer strings.
          func bytes(_ key: CodingKeys) -> Int64? {
            if let integer = try? fields.decode(Int64.self, forKey: key) { return integer }
            return (try? fields.decode(String.self, forKey: key)).flatMap(Int64.init)
          }
          used = bytes(.used)
          total = bytes(.total)
        }
      }
    }
  }
}
