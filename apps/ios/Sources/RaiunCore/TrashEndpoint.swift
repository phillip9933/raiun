import Foundation

/// Dedicated read-only bin scope; ordinary DAV resource policy is unchanged.
struct TrashEndpoint {
  let account: CloudAccount
  let space: CloudSpace
  let url: URL
  private let policy: EndpointPolicy

  init(account: CloudAccount, space: CloudSpace) throws {
    guard
      [account.id, space.id, space.rootItemID].allSatisfy({
        !$0.isEmpty && $0.utf8.count <= 4_096
          && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      })
    else { throw CloudError.invalidEndpoint }
    let policy = try EndpointPolicy(server: account.server)
    try policy.davRoot(space.davRoot)
    guard let storage = space.davRoot.cloudPathSegments.last else {
      throw CloudError.invalidEndpoint
    }
    let url = account.server.appendingPathComponent("dav/spaces/trash-bin")
      .appendingPathComponent(storage)
    try policy.sameOrigin(url)
    self.account = account
    self.space = space
    self.url = url
    self.policy = policy
  }

  static func exactPath(_ url: URL) -> [Data] { url.cloudPathSegments.map { Data($0.utf8) } }

  func responseURL(_ href: String) throws -> URL {
    let value = href.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, value.utf8.count <= 16_384,
      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
      let raw = URLComponents(string: value), raw.query == nil, raw.fragment == nil,
      raw.user == nil, raw.password == nil
    else { throw CloudError.invalidResponse }
    // Validate before URL resolution can erase traversal segments.
    var syntax = URLComponents()
    syntax.scheme = "https"
    syntax.host = "syntax.invalid"
    syntax.percentEncodedPath =
      raw.percentEncodedPath.hasPrefix("/")
      ? raw.percentEncodedPath : "/" + raw.percentEncodedPath
    guard let syntaxURL = syntax.url else { throw CloudError.invalidResponse }
    try EndpointPolicy.validate(syntaxURL)
    guard var base = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidResponse
    }
    base.percentEncodedPath += "/"
    guard let baseURL = base.url, let result = URL(string: value, relativeTo: baseURL)?.absoluteURL
    else { throw CloudError.invalidResponse }
    try policy.sameOrigin(result)
    let root = Self.exactPath(url)
    let path = Self.exactPath(result)
    guard path == root || (path.count == root.count + 1 && Array(path.prefix(root.count)) == root)
    else { throw CloudError.invalidResponse }
    return result
  }
}
