import Foundation

/// Retains only one bounded response subtree at a time, plus admitted locators
/// and duplicate-detection keys. No document tree grows with the inventory.
final class FavoriteInventoryParser: NSObject, XMLParserDelegate {
  static let maximumBytes = 32 * 1_024 * 1_024
  static let maximumItems = 100_000
  private static let ownCloud = "http://owncloud.org/ns"
  private let account: CloudAccount
  private let endpoint: URL
  private let policy: EndpointPolicy
  private let owners: [Data: CloudSpace]
  private let rootDepth: Int
  private var stack: [SearchXMLNode] = []
  private var locators: [FavoriteLocator] = []
  private var identities = Set<[Data]>()
  private var paths = Set<Data>()
  private var nodes = 0
  private var rowNodes = 0
  private var rowCount = 0
  private var sawRoot = false
  private var failure: (any Error)?

  private init(account: CloudAccount, spaces: [CloudSpace], endpoint: URL) throws {
    self.account = account
    self.endpoint = endpoint
    let policy = try EndpointPolicy(server: account.server)
    try policy.sameOrigin(endpoint)
    try SearchReportParser.validateSpaces(spaces, policy: policy)
    self.policy = policy
    rootDepth = account.server.appendingPathComponent("dav/spaces").cloudPathSegments.count + 1
    owners = Dictionary(
      uniqueKeysWithValues: spaces.map { (Self.pathKey($0.davRoot.cloudPathSegments), $0) })
    super.init()
  }

  static func parse(
    _ response: HTTPResponse, account: CloudAccount, spaces: [CloudSpace], endpoint: URL
  ) throws -> FavoriteSnapshot {
    try Task.checkCancellation()
    guard !account.id.isEmpty else { throw CloudError.invalidEndpoint }
    guard response.status == 207 else { throw CloudError.http(response.status) }
    try HTTPResponse.validateContentRange(response.contentRange)
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard let text = String(data: response.body, encoding: .utf8),
      !text.localizedCaseInsensitiveContains("<!DOCTYPE"),
      !text.localizedCaseInsensitiveContains("<!ENTITY")
    else { throw CloudError.invalidResponse }
    let delegate = try FavoriteInventoryParser(account: account, spaces: spaces, endpoint: endpoint)
    let parser = XMLParser(data: response.body)
    parser.shouldProcessNamespaces = true
    parser.shouldResolveExternalEntities = false
    parser.delegate = delegate
    let parsed = parser.parse()
    if let failure = delegate.failure { throw failure }
    try Task.checkCancellation()
    guard parsed, delegate.sawRoot, delegate.stack.isEmpty,
      delegate.locators.count == delegate.rowCount
    else { throw CloudError.invalidResponse }
    try validateCount(response.contentRange, count: delegate.rowCount)
    return FavoriteSnapshot(
      accountID: account.id, server: account.server, spaces: spaces, locators: delegate.locators)
  }

  private static func validateCount(_ header: String?, count: Int) throws {
    guard let header else {
      guard count == 0 else { throw FavoriteInventoryError.incompleteResponse }
      return
    }
    let parts = header.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, digits(parts[1]), let total = Int(parts[1]), total <= maximumItems
    else {
      throw FavoriteInventoryError.incompleteResponse
    }
    var range = parts[0]
    if let space = range.firstIndex(of: " ") {
      let unit = range[..<space]
      guard !unit.isEmpty,
        unit.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) })
      else { throw FavoriteInventoryError.incompleteResponse }
      range = range[range.index(after: space)...]
    }
    if range != "*" {
      let bounds = range.split(separator: "-", omittingEmptySubsequences: false)
      guard bounds.count == 2, digits(bounds[0]), digits(bounds[1]) else {
        throw FavoriteInventoryError.incompleteResponse
      }
    }
    guard count == total else { throw FavoriteInventoryError.incompleteResponse }
  }

  private static func digits(_ value: Substring) -> Bool {
    !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
  }

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
    qualifiedName qName: String?, attributes attributeDict: [String: String]
  ) {
    guard checkCancellation(parser) else { return }
    nodes += 1
    guard nodes <= 2_000_001, stack.count < 16 else {
      reject(parser)
      return
    }
    let namespace = namespaceURI ?? ""
    if stack.isEmpty {
      guard !sawRoot, elementName == "multistatus", namespace == "DAV:" else {
        reject(parser)
        return
      }
      sawRoot = true
    } else if stack.count == 1 {
      guard elementName == "response", namespace == "DAV:" else {
        reject(parser)
        return
      }
      rowCount += 1
      rowNodes = 0
      guard rowCount <= Self.maximumItems else {
        reject(parser, error: FavoriteInventoryError.incompleteResponse)
        return
      }
    }
    if stack.count >= 1 {
      rowNodes += 1
      guard rowNodes <= 256 else {
        reject(parser)
        return
      }
    }
    let node = SearchXMLNode(elementName, namespace: namespace)
    // The envelope never retains response nodes after they have been validated.
    if stack.count > 1 { stack.last?.children.append(node) }
    stack.append(node)
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    guard checkCancellation(parser) else { return }
    guard let node = stack.last else {
      if !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { reject(parser) }
      return
    }
    if stack.count == 1 {
      if !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { reject(parser) }
      return
    }
    guard node.text.utf8.count + string.utf8.count <= 16_384 else {
      reject(parser)
      return
    }
    node.text += string
  }

  func parser(_ parser: XMLParser, foundCDATA cdataBlock: Data) {
    guard let text = String(data: cdataBlock, encoding: .utf8) else {
      reject(parser)
      return
    }
    self.parser(parser, foundCharacters: text)
  }

  func parser(
    _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
    qualifiedName qName: String?
  ) {
    guard checkCancellation(parser), let node = stack.last,
      node.name == elementName, node.namespace == (namespaceURI ?? "")
    else {
      reject(parser)
      return
    }
    if stack.count == 2 {
      do {
        try admit(node)
      } catch {
        reject(parser, error: error)
        return
      }
    }
    stack.removeLast()
  }

  private func admit(_ row: SearchXMLNode) throws {
    try Task.checkCancellation()
    try row.requireWhitespace()
    guard
      row.children.allSatisfy({ $0.namespace == "DAV:" && ["href", "propstat"].contains($0.name) })
    else { throw CloudError.invalidResponse }
    let href = try row.only("href")
    guard href.children.isEmpty else { throw CloudError.invalidResponse }
    let url = try SearchReportParser.location(href.text, endpoint: endpoint, policy: policy)
    let parts = url.cloudPathSegments
    guard paths.insert(Self.pathKey(parts)).inserted else { throw CloudError.invalidResponse }
    guard let space = owners[Self.pathKey(Array(parts.prefix(rootDepth)))] else {
      throw FavoriteInventoryError.unsupportedLocation
    }
    let id = try fileID(row)
    guard identities.insert([Data(space.id.utf8), Data(id.utf8)]).inserted else {
      throw CloudError.invalidResponse
    }
    if parts.count == rootDepth {
      guard id.utf8.elementsEqual(space.rootItemID.utf8) else { throw CloudError.invalidResponse }
      throw FavoriteInventoryError.unsupportedLocation
    }
    guard !parts.contains(where: { $0.lowercased().hasSuffix(".vault") }) else {
      throw FavoriteInventoryError.unsupportedLocation
    }
    try policy.resource(url, in: space.davRoot, allowRoot: false)
    locators.append(FavoriteLocator(accountID: account.id, space: space, resourceID: id, url: url))
  }

  private func fileID(_ row: SearchXMLNode) throws -> String {
    let stats = row.direct("propstat")
    guard !stats.isEmpty else { throw CloudError.invalidResponse }
    var seen = Set<String>()
    var id: String?
    for stat in stats {
      try stat.requireWhitespace()
      guard stat.children.count == 2 else { throw CloudError.invalidResponse }
      let status = try stat.only("status")
      guard status.children.isEmpty else { throw CloudError.invalidResponse }
      let fields = status.text.split(whereSeparator: { $0.isWhitespace })
      guard fields.count >= 2, ["HTTP/1.1", "HTTP/2", "HTTP/2.0"].contains(String(fields[0])),
        ["200", "404"].contains(String(fields[1]))
      else { throw CloudError.invalidResponse }
      let prop = try stat.only("prop")
      try prop.requireWhitespace()
      guard !prop.children.isEmpty else { throw CloudError.invalidResponse }
      for value in prop.children {
        guard seen.insert(value.namespace + "|" + value.name).inserted else {
          throw CloudError.invalidResponse
        }
        if fields[1] == "404" {
          guard value.children.isEmpty,
            value.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          else { throw CloudError.invalidResponse }
        } else if value.namespace == Self.ownCloud && value.name == "fileid" {
          let candidate = value.text.trimmingCharacters(in: .whitespacesAndNewlines)
          guard value.children.isEmpty, !candidate.isEmpty, candidate.utf8.count <= 4_096,
            !candidate.unicodeScalars.contains(where: {
              CharacterSet.controlCharacters.contains($0)
            })
          else { throw CloudError.invalidResponse }
          id = candidate
        }
      }
    }
    guard let id else { throw CloudError.invalidResponse }
    return id
  }

  func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?)
    -> Data?
  {
    reject(parser)
    return nil
  }

  private func checkCancellation(_ parser: XMLParser) -> Bool {
    guard !Task.isCancelled else {
      reject(parser, error: CancellationError())
      return false
    }
    return true
  }

  private func reject(_ parser: XMLParser, error: any Error = CloudError.invalidResponse) {
    if failure == nil { failure = error }
    parser.abortParsing()
  }

  private static func pathKey(_ components: [String]) -> Data {
    Data(components.joined(separator: "/").utf8)
  }
}
