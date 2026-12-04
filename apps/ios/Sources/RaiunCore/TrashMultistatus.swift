import Foundation

/// Complete bounded inventory only; never returns a silently truncated snapshot.
enum TrashMultistatus {
  static let maximumBytes = 2 * 1_024 * 1_024
  static let maximumEntries = 1_000
  private static let ownCloud = "http://owncloud.org/ns"

  static func parse(_ data: Data, endpoint: TrashEndpoint) throws -> [TrashEntry] {
    try Task.checkCancellation()
    guard data.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
      throw CloudError.invalidResponse
    }
    let declaration = text.trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
    if declaration.hasPrefix("<?xml"), let end = declaration.range(of: "?>") {
      let header = declaration[..<end.lowerBound].lowercased().filter { !$0.isWhitespace }
      if let encoding = header.range(of: "encoding=") {
        let value = header[encoding.upperBound...]
        guard value.hasPrefix("\"utf-8\"") || value.hasPrefix("'utf-8'") else {
          throw CloudError.invalidResponse
        }
      }
    }
    // Reuse the existing entity/DTD, node/depth/text and cancellation protections.
    let document = try SearchXML.document(data)
    try document.requireWhitespace()
    guard document.name == "multistatus", document.namespace == "DAV:",
      document.children.allSatisfy({ $0.name == "response" && $0.namespace == "DAV:" })
    else { throw CloudError.invalidResponse }
    guard document.children.count <= maximumEntries + 1 else {
      throw TrashInventoryError.listingTooLarge
    }
    var paths = Set<[Data]>()
    var identities = Set<Data>()
    var entries: [TrashEntry] = []
    // OpenCloud 9 emits UTC timestamps using Go's time.RFC1123Z.
    let rfc1123Dates = DateFormatter()
    rfc1123Dates.locale = Locale(identifier: "en_US_POSIX")
    rfc1123Dates.calendar = Calendar(identifier: .gregorian)
    rfc1123Dates.timeZone = TimeZone(secondsFromGMT: 0)
    rfc1123Dates.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
    rfc1123Dates.isLenient = false
    for response in document.children {
      try Task.checkCancellation()
      try response.requireWhitespace()
      guard
        response.children.allSatisfy({
          $0.namespace == "DAV:" && ["href", "status", "propstat"].contains($0.name)
        })
      else { throw CloudError.invalidResponse }
      let href = try response.only("href")
      guard href.children.isEmpty else { throw CloudError.invalidResponse }
      let url = try endpoint.responseURL(href.text)
      guard paths.insert(TrashEndpoint.exactPath(url)).inserted else {
        throw CloudError.invalidResponse
      }
      let properties = try TrashProperties(response)
      if TrashEndpoint.exactPath(url) == TrashEndpoint.exactPath(endpoint.url) { continue }
      let type = try properties.required("resourcetype")
      try type.requireWhitespace()
      guard type.children.count <= 1,
        type.children.allSatisfy({
          $0.name == "collection" && $0.namespace == "DAV:" && $0.children.isEmpty
            && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })
      else { throw CloudError.invalidResponse }
      let id = url.lastPathComponent
      try safeComponent(id)
      guard identities.insert(Data(id.utf8)).inserted else { throw CloudError.invalidResponse }
      let name =
        try properties.text(
          "trashbin-original-filename", namespace: ownCloud, preservingWhitespace: true) ?? id
      try safeComponent(name)
      let path = try originalPath(
        properties.text(
          "trashbin-original-location", namespace: ownCloud, preservingWhitespace: true))
      let mime = try properties.text("getcontenttype")
      let marker = try properties.text("integrity-id", namespace: "ocrclone")
      let encrypted =
        name.lowercased().hasSuffix(".vault")
        || path?.split(separator: "/").contains(where: { $0.lowercased().hasSuffix(".vault") })
          == true
        || mime?.caseInsensitiveCompare("application/vnd.opencloud.vault") == .orderedSame
        || marker?.isEmpty == false
      let folder = !type.children.isEmpty
      let size = try size(properties, folder: folder)
      let date = try properties.text("trashbin-delete-datetime", namespace: ownCloud)
      entries.append(
        TrashEntry(
          accountID: endpoint.account.id, spaceID: endpoint.space.id, id: id, name: name,
          originalPath: path, isFolder: folder,
          deletedAt: date.flatMap { deletedDate($0, rfc1123: rfc1123Dates) }, size: size,
          encryption: encrypted ? .encrypted : .unknown))
      guard entries.count <= maximumEntries else { throw TrashInventoryError.listingTooLarge }
    }
    try Task.checkCancellation()
    return entries
  }

  private static func safeComponent(_ value: String) throws {
    guard value.utf8.count <= 4_096 else { throw CloudError.invalidResponse }
    do { try EndpointPolicy.validateName(value) } catch CloudError.vaultUnsupported {
      // Inventory may display known encrypted names; it grants no ordinary-file authority.
    } catch {
      throw CloudError.invalidResponse
    }
  }

  private static func originalPath(_ value: String?) throws -> String? {
    guard let value else { return nil }
    guard !value.contains("//") else { throw CloudError.invalidResponse }
    let path = value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard !path.isEmpty else { return nil }
    guard path.utf8.count <= 4_096 else { throw CloudError.invalidResponse }
    for component in path.split(separator: "/", omittingEmptySubsequences: false) {
      try safeComponent(String(component))
    }
    return "/" + path
  }

  private static func size(_ properties: TrashProperties, folder: Bool) throws -> Int64? {
    let aggregate = nonnegativeSize(try properties.text("size", namespace: ownCloud))
    if folder { return aggregate }
    return nonnegativeSize(try properties.text("getcontentlength")) ?? aggregate
  }

  private static func nonnegativeSize(_ raw: String?) -> Int64? {
    guard let raw, let value = Int64(raw), value >= 0 else { return nil }
    return value
  }

  private static func deletedDate(_ value: String, rfc1123: DateFormatter) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value) {
      return date
    }
    guard let date = rfc1123.date(from: value),
      rfc1123.string(from: date).utf8.elementsEqual(value.utf8)
    else { return nil }
    return date
  }
}

private struct TrashProperties {
  private var values: [String: SearchXMLNode] = [:]

  init(_ response: SearchXMLNode) throws {
    let statuses = response.direct("status")
    guard statuses.count <= 1 else { throw CloudError.invalidResponse }
    if let status = statuses.first {
      let code = try Self.code(status)
      guard (200..<300).contains(code) else { throw CloudError.http(code) }
    }
    var seen = Set<String>()
    for stat in response.direct("propstat") {
      try stat.requireWhitespace()
      guard stat.children.count == 2 else { throw CloudError.invalidResponse }
      let code = try Self.code(stat.only("status"))
      guard code == 200 || code == 404 else { throw CloudError.http(code) }
      let prop = try stat.only("prop")
      try prop.requireWhitespace()
      guard !prop.children.isEmpty else { throw CloudError.invalidResponse }
      for node in prop.children {
        let key = node.namespace + "|" + node.name
        guard seen.insert(key).inserted else { throw CloudError.invalidResponse }
        if code == 404 {
          guard node.children.isEmpty,
            node.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          else { throw CloudError.invalidResponse }
        } else {
          values[key] = node
        }
      }
    }
  }

  func required(_ name: String) throws -> SearchXMLNode {
    guard let value = values["DAV:|" + name] else { throw CloudError.invalidResponse }
    return value
  }

  func text(
    _ name: String, namespace: String = "DAV:", preservingWhitespace: Bool = false
  ) throws -> String? {
    guard let node = values[namespace + "|" + name] else { return nil }
    guard node.children.isEmpty else { throw CloudError.invalidResponse }
    let trimmed = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let value = preservingWhitespace ? node.text : trimmed
    guard value.utf8.count <= 4_096,
      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidResponse }
    return trimmed.isEmpty ? nil : value
  }

  private static func code(_ status: SearchXMLNode) throws -> Int {
    guard status.children.isEmpty else { throw CloudError.invalidResponse }
    let parts = status.text.split(whereSeparator: { $0.isWhitespace })
    guard parts.count >= 2, ["HTTP/1.1", "HTTP/2", "HTTP/2.0"].contains(String(parts[0])),
      parts[1].utf8.count == 3, parts[1].utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
      let code = Int(parts[1]), (100...599).contains(code)
    else { throw CloudError.invalidResponse }
    return code
  }
}
