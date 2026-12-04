import Foundation

struct EndpointPolicy: Sendable {
  let server: URL

  init(server: URL) throws {
    try Self.validate(server)
    self.server = server
  }

  static func validate(_ url: URL, allowQuery: Bool = false) throws {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
      parts.user == nil, parts.password == nil, parts.fragment == nil,
      allowQuery || parts.query == nil
    else { throw CloudError.invalidEndpoint }
    let raw = parts.percentEncodedPath
    guard !raw.contains("\\"), !raw.contains("//") else { throw CloudError.invalidEndpoint }
    for segment in raw.split(separator: "/", omittingEmptySubsequences: true) {
      guard let decoded = String(segment).removingPercentEncoding,
        decoded != ".", decoded != "..", !decoded.contains("/"), !decoded.contains("\\"),
        !Self.containsEncodedSeparatorOrTraversal(decoded),
        !decoded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      else { throw CloudError.invalidEndpoint }
    }
  }

  func sameOrigin(_ url: URL, allowQuery: Bool = false) throws {
    try Self.validate(url, allowQuery: allowQuery)
    guard server.scheme?.lowercased() == url.scheme?.lowercased(),
      server.host?.lowercased() == url.host?.lowercased(),
      (server.port ?? 443) == (url.port ?? 443)
    else { throw CloudError.invalidEndpoint }
  }

  func graphEndpoint() -> URL {
    server.appendingPathComponent("graph/v1.0/me/drives")
  }

  func graphPage(_ url: URL) throws {
    try sameOrigin(url, allowQuery: true)
    guard url.path.utf8.elementsEqual(graphEndpoint().path.utf8) else {
      throw CloudError.invalidEndpoint
    }
  }

  func davRoot(_ url: URL) throws {
    try sameOrigin(url)
    let prefix = server.appendingPathComponent("dav/spaces").cloudPathSegments
    guard url.cloudPathSegments.count == prefix.count + 1,
      Self.exactSegments(Array(url.cloudPathSegments.prefix(prefix.count)), prefix)
    else { throw CloudError.invalidEndpoint }
    try refuseVault(url)
  }

  /// Use only after establishing the exact authenticated Graph Space and DAV root path.
  static func matchesRepeatedDAVSpaceRootID(
    _ id: String, graphRootID: String, rootPathComponent: String?
  ) -> Bool {
    guard !graphRootID.contains("!"),
      rootPathComponent?.utf8.elementsEqual(graphRootID.utf8) == true
    else { return false }
    let parts = graphRootID.split(separator: "$", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
    return id.utf8.elementsEqual("\(graphRootID)!\(parts[1])".utf8)
  }

  func resource(_ url: URL, in root: URL, allowRoot: Bool = true) throws {
    try davRoot(root)
    try sameOrigin(url)
    let rootParts = root.cloudPathSegments
    let itemParts = url.cloudPathSegments
    guard itemParts.count >= rootParts.count + (allowRoot ? 0 : 1),
      Self.exactSegments(Array(itemParts.prefix(rootParts.count)), rootParts)
    else { throw CloudError.invalidEndpoint }
    try refuseVault(url)
  }

  /// Nested vault reads admit only the exact proved boundary and its
  /// descendants. Ordinary paths continue to use `resource`.
  func vaultFolderResource(
    _ url: URL, in vaultRoot: URL, ordinarySpaceRoot: URL, allowRoot: Bool = true
  ) throws {
    try sameOrigin(vaultRoot)
    try resource(vaultRoot.deletingLastPathComponent(), in: ordinarySpaceRoot)
    try sameOrigin(url)
    let rootParts = vaultRoot.cloudPathSegments
    let itemParts = url.cloudPathSegments
    guard itemParts.count >= rootParts.count + (allowRoot ? 0 : 1),
      Self.exactSegments(Array(itemParts.prefix(rootParts.count)), rootParts)
    else { throw CloudError.invalidEndpoint }
    guard !itemParts.dropFirst(rootParts.count).contains(where: Self.isVaultName) else {
      throw CloudError.vaultUnsupported
    }
  }

  func child(name: String, parent: URL, root: URL) throws -> URL {
    try Self.validateName(name)
    try resource(parent, in: root)
    let result = parent.appendingPathComponent(name)
    try resource(result, in: root, allowRoot: false)
    return result
  }

  static func validateName(_ value: String) throws {
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      value != ".", value != "..", !value.contains("/"), !value.contains("\\"),
      !Self.containsEncodedSeparatorOrTraversal(value),
      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidName }
    guard !value.lowercased().hasSuffix(".vault") else { throw CloudError.vaultUnsupported }
  }

  func refuseVault(_ url: URL) throws {
    guard !url.cloudPathSegments.contains(where: Self.isVaultName) else {
      throw CloudError.vaultUnsupported
    }
  }

  private static func isVaultName(_ name: String) -> Bool {
    name.lowercased().hasSuffix(".vault")
  }

  /// Server path components are opaque. Swift's linguistic equality must not
  /// merge distinct Unicode spellings when checking an account or Space path.
  private static func exactSegments(_ left: [String], _ right: [String]) -> Bool {
    left.count == right.count
      && zip(left, right).allSatisfy { pair in
        pair.0.utf8.elementsEqual(pair.1.utf8)
      }
  }

  private static func containsEncodedSeparatorOrTraversal(_ value: String) -> Bool {
    var candidate = value
    // Repeated encoding must not turn a permitted segment into path syntax downstream.
    for _ in 0..<8 {
      guard let decoded = candidate.removingPercentEncoding, decoded != candidate else {
        return false
      }
      if decoded == "." || decoded == ".." || decoded.contains("/") || decoded.contains("\\")
        || decoded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      {
        return true
      }
      candidate = decoded
    }
    return candidate.contains("%")
  }
}

extension URL {
  var cloudPathSegments: [String] { path.split(separator: "/").map(String.init) }
}
