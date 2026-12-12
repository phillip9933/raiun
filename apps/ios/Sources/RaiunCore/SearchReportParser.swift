import Foundation

/// Rejects partial or ambiguous metadata instead of silently turning failures
/// into an empty result. This is still a capped search, never a full inventory.
enum SearchReportParser {
  static let maximumBytes = 2 * 1_024 * 1_024
  private static let ownCloud = "http://owncloud.org/ns"

  static func parse(
    _ data: Data, account: CloudAccount, spaces: [CloudSpace], endpoint: URL, pattern: String
  ) throws -> SearchPage {
    try Task.checkCancellation()
    guard data.count <= maximumBytes else { throw CloudError.responseTooLarge }
    let policy = try EndpointPolicy(server: account.server)
    try policy.sameOrigin(endpoint)
    try validateSpaces(spaces, policy: policy)
    let document = try SearchXML.document(data)
    guard document.name == "multistatus", document.namespace == "DAV:",
      document.children.count <= SearchClient.requestLimit,
      document.children.allSatisfy({ $0.name == "response" && $0.namespace == "DAV:" })
    else { throw CloudError.invalidResponse }
    try document.requireWhitespace()
    var paths = Set<[Data]>()
    var identities = Set<[Data]>()
    var locators: [SearchLocator] = []
    let dateFormatter = DateFormatter()
    dateFormatter.locale = Locale(identifier: "en_US_POSIX")
    dateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
    dateFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    for response in document.children {
      try Task.checkCancellation()
      try response.requireWhitespace()
      guard
        response.children.allSatisfy({
          $0.namespace == "DAV:" && ["href", "propstat"].contains($0.name)
        })
      else { throw CloudError.invalidResponse }
      let href = try response.only("href")
      guard href.children.isEmpty else { throw CloudError.invalidResponse }
      let url = try location(href.text, endpoint: endpoint, policy: policy)
      let parts = url.cloudPathSegments
      let owners = spaces.filter {
        exactPath(Array(parts.prefix($0.davRoot.cloudPathSegments.count)))
          == exactPath($0.davRoot.cloudPathSegments)
      }
      guard owners.count == 1, let space = owners.first,
        paths.insert(exactPath(parts)).inserted
      else { throw CloudError.invalidResponse }
      let properties = try SearchProperties(response)
      let resourceID = try properties.resourceID()
      guard identities.insert([Data(space.id.utf8), Data(resourceID.utf8)]).inserted,
        exactPath(parts) != exactPath(space.davRoot.cloudPathSegments)
          || resourceID.utf8.elementsEqual(space.rootItemID.utf8)
      else { throw CloudError.invalidResponse }
      let resourceType = try properties.required("resourcetype")
      try resourceType.requireWhitespace()
      guard resourceType.children.count <= 1,
        resourceType.children.allSatisfy({
          $0.name == "collection" && $0.namespace == "DAV:" && $0.children.isEmpty
            && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })
      else { throw CloudError.invalidResponse }
      let isRoot = exactPath(parts) == exactPath(space.davRoot.cloudPathSegments)
      guard !isRoot || !resourceType.children.isEmpty else { throw CloudError.invalidResponse }
      let name = try properties.optional("name", namespace: ownCloud) ?? url.lastPathComponent
      let mime = try properties.marker("getcontenttype")
      let integrity = try properties.marker("integrity-id", namespace: "ocrclone")
      let encrypted =
        !integrity.isEmpty
        || mime.caseInsensitiveCompare("application/vnd.opencloud.vault") == .orderedSame
        || name.lowercased().hasSuffix(".vault")
        || parts.contains(where: { $0.lowercased().hasSuffix(".vault") })
      if encrypted { continue }
      if isRoot { continue }
      try policy.resource(url, in: space.davRoot)
      try EndpointPolicy.validateName(name)
      let isFolder = !resourceType.children.isEmpty
      let size = properties.presentationHint("getcontentlength", maximumBytes: 19).flatMap {
        $0.utf8.allSatisfy { (48...57).contains($0) } ? Int64($0) : nil
      }
      let modifiedAt = properties.presentationHint("getlastmodified", maximumBytes: 64)
        .flatMap(dateFormatter.date(from:))
      locators.append(
        SearchLocator(
          accountID: account.id, space: space, resourceID: resourceID, url: url,
          name: name, isFolder: isFolder, listedFileType: isFolder ? nil : listedFileType(mime),
          size: isFolder ? nil : size, modifiedAt: modifiedAt))
    }
    try Task.checkCancellation()
    return SearchPage(
      accountID: account.id, pattern: pattern,
      locators: Array(locators.prefix(SearchClient.displayLimit)),
      isCapped: document.children.count > SearchClient.displayLimit)
  }

  private static func listedFileType(_ mime: String) -> CloudItem.ListedFileType? {
    let type = mime.prefix { $0 != ";" }.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = type.split(separator: "/", omittingEmptySubsequences: false)
    guard type.utf8.count <= 255, parts.count == 2, !parts[1].isEmpty,
      type.utf8.allSatisfy({ (33...126).contains($0) })
    else { return nil }
    return CloudItem.ListedFileType(mediaType: type.lowercased())
  }

  static func validateSpaces(_ spaces: [CloudSpace], policy: EndpointPolicy) throws {
    var spaceIDs = Set<Data>()
    var roots = Set<[Data]>()
    for space in spaces {
      try Task.checkCancellation()
      try policy.davRoot(space.davRoot)
      guard !space.id.isEmpty, !space.rootItemID.isEmpty,
        spaceIDs.insert(Data(space.id.utf8)).inserted,
        roots.insert(exactPath(space.davRoot.cloudPathSegments)).inserted
      else { throw CloudError.invalidResponse }
    }
  }

  private static func exactPath(_ components: [String]) -> [Data] {
    components.map { Data($0.utf8) }
  }

  // Shared by the complete Favorites parser; normalization rules remain identical.
  static func location(
    _ href: String, endpoint: URL, policy: EndpointPolicy
  ) throws -> URL {
    let value = href.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, let raw = URLComponents(string: value), raw.query == nil,
      raw.fragment == nil, raw.user == nil, raw.password == nil,
      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidResponse }
    // Validate unresolved syntax first: relative URL resolution can erase dot
    // segments, and percent-encoded separators must never become path syntax.
    var syntax = URLComponents()
    syntax.scheme = "https"
    syntax.host = "syntax.invalid"
    syntax.percentEncodedPath =
      raw.percentEncodedPath.hasPrefix("/")
      ? raw.percentEncodedPath : "/" + raw.percentEncodedPath
    guard let syntaxURL = syntax.url else { throw CloudError.invalidResponse }
    try EndpointPolicy.validate(syntaxURL)
    guard let resolved = URL(string: value, relativeTo: endpoint)?.absoluteURL else {
      throw CloudError.invalidResponse
    }
    try policy.sameOrigin(resolved)
    guard var canonical = URLComponents(url: resolved, resolvingAgainstBaseURL: false),
      let alias = URLComponents(
        url: policy.server.appendingPathComponent("remote.php/dav/spaces"),
        resolvingAgainstBaseURL: false)?.percentEncodedPath,
      let target = URLComponents(
        url: policy.server.appendingPathComponent("dav/spaces"),
        resolvingAgainstBaseURL: false)?.percentEncodedPath
    else { throw CloudError.invalidResponse }
    // Only the documented search alias is normalized; other prefixes stay invalid.
    if canonical.percentEncodedPath == alias || canonical.percentEncodedPath.hasPrefix(alias + "/")
    {
      canonical.percentEncodedPath = target + canonical.percentEncodedPath.dropFirst(alias.count)
    }
    guard let url = canonical.url else { throw CloudError.invalidResponse }
    try policy.sameOrigin(url)
    return url
  }
}

private struct SearchProperties {
  private struct Property {
    let node: SearchXMLNode
    let status: Int
  }
  private var values: [String: Property] = [:]

  init(_ response: SearchXMLNode) throws {
    let stats = response.direct("propstat")
    guard !stats.isEmpty else { throw CloudError.invalidResponse }
    for stat in stats {
      try stat.requireWhitespace()
      guard stat.children.count == 2 else { throw CloudError.invalidResponse }
      let status = try stat.only("status")
      guard status.children.isEmpty else { throw CloudError.invalidResponse }
      let fields = status.text.split(whereSeparator: { $0.isWhitespace })
      guard fields.count >= 2, ["HTTP/1.1", "HTTP/2", "HTTP/2.0"].contains(String(fields[0])),
        ["200", "404"].contains(String(fields[1])), let code = Int(fields[1])
      else { throw CloudError.invalidResponse }
      let prop = try stat.only("prop")
      try prop.requireWhitespace()
      guard !prop.children.isEmpty else { throw CloudError.invalidResponse }
      for node in prop.children {
        let key = Self.key(node.name, node.namespace)
        guard values[key] == nil else { throw CloudError.invalidResponse }
        if code == 404 {
          guard node.children.isEmpty,
            node.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          else { throw CloudError.invalidResponse }
        }
        values[key] = Property(node: node, status: code)
      }
    }
  }

  func required(_ name: String, namespace: String = "DAV:") throws -> SearchXMLNode {
    guard let property = values[Self.key(name, namespace)], property.status == 200 else {
      throw CloudError.invalidResponse
    }
    return property.node
  }

  func optional(_ name: String, namespace: String = "DAV:") throws -> String? {
    guard let property = values[Self.key(name, namespace)], property.status == 200 else {
      return nil
    }
    guard property.node.children.isEmpty else { throw CloudError.invalidResponse }
    let text = property.node.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.utf8.count <= 4_096,
      !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidResponse }
    return text.isEmpty ? nil : text
  }

  // A missing or unusable display hint cannot grant access or invalidate a locator.
  func presentationHint(_ name: String, maximumBytes: Int) -> String? {
    guard let property = values[Self.key(name, "DAV:")], property.status == 200,
      property.node.children.isEmpty, property.node.text.utf8.count <= maximumBytes
    else { return nil }
    let text = property.node.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty,
      !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { return nil }
    return text
  }

  func marker(_ name: String, namespace: String = "DAV:") throws -> String {
    guard let property = values[Self.key(name, namespace)] else { throw CloudError.invalidResponse }
    if property.status == 404 { return "" }
    return try optional(name, namespace: namespace) ?? ""
  }

  func resourceID() throws -> String {
    let fileID = try optional("fileid", namespace: "http://owncloud.org/ns")
    let alternate = try optional("id", namespace: "http://owncloud.org/ns")
    // These are alternative server identifiers, not aliases guaranteed equal.
    // As in ordinary DAV browsing and Android, successful fileid takes priority.
    guard let id = fileID ?? alternate else { throw CloudError.invalidResponse }
    return id
  }

  private static func key(_ name: String, _ namespace: String) -> String { namespace + "|" + name }
}
