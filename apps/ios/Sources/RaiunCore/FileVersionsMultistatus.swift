import Foundation

/// Feature-local limits retain the Android byte/response ceiling without widening SearchXML.
enum FileVersionsMultistatus {
  static let maximumBytes = 2_000_000
  static let maximumResponses = 10_001

  static func parse(_ data: Data, endpoint: FileVersionsEndpoint) throws -> [RemoteFileVersion] {
    try Task.checkCancellation()
    guard data.count <= maximumBytes else { throw CloudError.responseTooLarge }
    let document = try FileVersionsXML.document(data)
    try document.requireWhitespace()
    guard document.name == "multistatus", document.namespace == "DAV:",
      document.children.allSatisfy({ $0.name == "response" && $0.namespace == "DAV:" })
    else { throw CloudError.invalidResponse }
    let base = FileVersionsEndpoint.path(endpoint.collection)
    var paths = Set<[Data]>()
    var versions: [RemoteFileVersion] = []
    let dates = DateFormatter()
    dates.locale = Locale(identifier: "en_US_POSIX")
    dates.timeZone = TimeZone(secondsFromGMT: 0)
    dates.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    dates.isLenient = false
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
      let path = FileVersionsEndpoint.path(url)
      guard paths.insert(path).inserted else { throw CloudError.invalidResponse }
      let properties = try successfulProperties(response)
      if path == base { continue }
      let type = properties["DAV:|resourcetype"]
      let collection = try type.map(isCollection) ?? false
      if collection && path == Array(base.dropLast()) { continue }
      guard path.count == base.count + 1, Array(path.dropLast()) == base else {
        throw CloudError.invalidResponse
      }
      // Non-successful propstats contribute no revision or fabricated properties.
      if properties.isEmpty || collection { continue }
      guard type != nil else { throw CloudError.invalidResponse }
      let id = url.lastPathComponent
      do { try FileVersionsEndpoint.component(id) } catch { throw CloudError.invalidResponse }
      let date = try text(properties["DAV:|getlastmodified"])
      let size = try text(properties["DAV:|getcontentlength"]).flatMap { Int64($0) }
      let tag = properties["DAV:|getetag"]
      if let tag {
        guard tag.children.isEmpty else { throw CloudError.invalidResponse }
      }
      versions.append(
        RemoteFileVersion(
          id: id, modifiedAt: date.flatMap { dates.date(from: $0) },
          size: size.flatMap { $0 >= 0 ? $0 : nil }, etag: tag?.text))
    }
    try Task.checkCancellation()
    let sorted = versions.sorted { left, right in
      switch (left.modifiedAt, right.modifiedAt) {
      case (let lhs?, let rhs?) where lhs != rhs: return lhs > rhs
      case (_?, nil): return true
      case (nil, _?): return false
      default: return left.id.utf8.lexicographicallyPrecedes(right.id.utf8)
      }
    }
    try Task.checkCancellation()
    return sorted
  }

  private static func successfulProperties(_ response: SearchXMLNode) throws -> [String:
    SearchXMLNode]
  {
    let statuses = response.direct("status")
    guard statuses.count <= 1 else { throw CloudError.invalidResponse }
    let responseCode = try statuses.first.map(code)
    var values: [String: SearchXMLNode] = [:]
    var seen = Set<String>()
    for stat in response.direct("propstat") {
      try stat.requireWhitespace()
      guard stat.children.count == 2 else { throw CloudError.invalidResponse }
      let status = try code(stat.only("status"))
      let prop = try stat.only("prop")
      try prop.requireWhitespace()
      guard !prop.children.isEmpty else { throw CloudError.invalidResponse }
      for node in prop.children {
        let key = node.namespace + "|" + node.name
        guard seen.insert(key).inserted else { throw CloudError.invalidResponse }
        if status == 200 { values[key] = node }
      }
    }
    if let responseCode, responseCode != 200 { return [:] }
    return values
  }

  private static func isCollection(_ node: SearchXMLNode) throws -> Bool {
    try node.requireWhitespace()
    guard node.children.count <= 1,
      node.children.allSatisfy({
        $0.name == "collection" && $0.namespace == "DAV:" && $0.children.isEmpty
          && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      })
    else { throw CloudError.invalidResponse }
    return !node.children.isEmpty
  }

  private static func text(_ node: SearchXMLNode?) throws -> String? {
    guard let node else { return nil }
    guard node.children.isEmpty else { throw CloudError.invalidResponse }
    let value = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
  }

  private static func code(_ node: SearchXMLNode) throws -> Int {
    guard node.children.isEmpty else { throw CloudError.invalidResponse }
    let parts = node.text.split(whereSeparator: { $0.isWhitespace })
    guard parts.count >= 2, ["HTTP/1.1", "HTTP/2", "HTTP/2.0"].contains(String(parts[0])),
      parts[1].utf8.count == 3, parts[1].utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
      let value = Int(parts[1]), (100...599).contains(value)
    else { throw CloudError.invalidResponse }
    return value
  }
}

private final class FileVersionsXML: NSObject, XMLParserDelegate {
  private static let maximumNodes = 100_000
  private static let maximumDepth = 16
  private static let maximumTextBytes = 16_384
  private var root: SearchXMLNode?
  private var stack: [SearchXMLNode] = []
  private var nodes = 0
  private var responses = 0
  private var failed = false
  private var cancelled = false
  private var tooManyResponses = false

  static func document(_ data: Data) throws -> SearchXMLNode {
    guard !data.contains(0), let text = String(data: data, encoding: .utf8),
      !text.localizedCaseInsensitiveContains("<!DOCTYPE"),
      !text.localizedCaseInsensitiveContains("<!ENTITY")
    else { throw CloudError.invalidResponse }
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
    let delegate = FileVersionsXML()
    let parser = XMLParser(data: data)
    parser.shouldProcessNamespaces = true
    parser.shouldResolveExternalEntities = false
    parser.delegate = delegate
    let parsed = parser.parse()
    if delegate.cancelled { throw CancellationError() }
    try Task.checkCancellation()
    if delegate.tooManyResponses { throw FileVersionsError.listingTooLarge }
    guard parsed, !delegate.failed, delegate.stack.isEmpty, let root = delegate.root else {
      throw CloudError.invalidResponse
    }
    return root
  }

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
    qualifiedName qName: String?, attributes attributeDict: [String: String]
  ) {
    nodes += 1
    if stack.count == 1 && elementName == "response" && namespaceURI == "DAV:" {
      responses += 1
      tooManyResponses = responses > FileVersionsMultistatus.maximumResponses
    }
    guard checkCancellation(parser), nodes <= Self.maximumNodes,
      stack.count < Self.maximumDepth, responses <= FileVersionsMultistatus.maximumResponses
    else {
      reject(parser)
      return
    }
    let node = SearchXMLNode(elementName, namespace: namespaceURI ?? "")
    if let parent = stack.last {
      parent.children.append(node)
    } else if root == nil {
      root = node
    } else {
      reject(parser)
      return
    }
    stack.append(node)
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    guard checkCancellation(parser) else { return }
    guard let node = stack.last else {
      if !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { reject(parser) }
      return
    }
    // Formatting whitespace must not lower the response ceiling for pretty XML.
    if node.namespace == "DAV:",
      ["multistatus", "response", "propstat", "prop", "resourcetype", "collection"].contains(
        node.name),
      string.allSatisfy({ $0.isWhitespace })
    {
      return
    }
    guard node.text.utf8.count + string.utf8.count <= Self.maximumTextBytes else {
      reject(parser)
      return
    }
    node.text += string
  }

  func parser(_ parser: XMLParser, foundCDATA data: Data) {
    guard let text = String(data: data, encoding: .utf8) else {
      reject(parser)
      return
    }
    self.parser(parser, foundCharacters: text)
  }

  func parser(
    _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
    qualifiedName qName: String?
  ) {
    guard stack.last?.name == elementName, stack.last?.namespace == (namespaceURI ?? "") else {
      reject(parser)
      return
    }
    stack.removeLast()
  }

  func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?)
    -> Data?
  {
    reject(parser)
    return nil
  }

  private func checkCancellation(_ parser: XMLParser) -> Bool {
    guard !Task.isCancelled else {
      cancelled = true
      reject(parser)
      return false
    }
    return true
  }

  private func reject(_ parser: XMLParser) {
    failed = true
    parser.abortParsing()
  }
}
