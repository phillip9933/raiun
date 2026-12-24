import Foundation

final class SearchXMLNode {
  let name: String
  let namespace: String
  var text = ""
  var children: [SearchXMLNode] = []

  init(_ name: String, namespace: String) {
    self.name = name
    self.namespace = namespace
  }

  func direct(_ name: String, namespace: String = "DAV:") -> [SearchXMLNode] {
    children.filter { $0.name == name && $0.namespace == namespace }
  }

  func only(_ name: String, namespace: String = "DAV:") throws -> SearchXMLNode {
    let matches = direct(name, namespace: namespace)
    guard matches.count == 1 else { throw CloudError.invalidResponse }
    return matches[0]
  }

  func requireWhitespace() throws {
    guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw CloudError.invalidResponse
    }
  }
}

/// Separate REPORT geometry and small bounds; browser PROPFIND requires a self
/// row and direct children, which are not requirements of account-wide search.
final class SearchXML: NSObject, XMLParserDelegate {
  static let maximumNodes = 8_192
  static let maximumDepth = 16
  static let maximumTextBytes = 16_384
  private var root: SearchXMLNode?
  private var stack: [SearchXMLNode] = []
  private var nodes = 0
  private var failed = false
  private var cancelled = false

  static func document(_ data: Data) throws -> SearchXMLNode {
    try Task.checkCancellation()
    guard let text = String(data: data, encoding: .utf8),
      !text.localizedCaseInsensitiveContains("<!DOCTYPE"),
      !text.localizedCaseInsensitiveContains("<!ENTITY")
    else { throw CloudError.invalidResponse }
    let delegate = SearchXML()
    let parser = XMLParser(data: data)
    parser.shouldProcessNamespaces = true
    parser.shouldResolveExternalEntities = false
    parser.delegate = delegate
    let parsed = parser.parse()
    if delegate.cancelled { throw CancellationError() }
    try Task.checkCancellation()
    // Foundation can deliver a complete first element and return true despite
    // a trailing parse error. Never act on that partial inventory.
    guard parsed, parser.parserError == nil, !delegate.failed, delegate.stack.isEmpty,
      let root = delegate.root
    else {
      throw CloudError.invalidResponse
    }
    return root
  }

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
    qualifiedName qName: String?, attributes attributeDict: [String: String]
  ) {
    nodes += 1
    guard checkCancellation(parser), nodes <= Self.maximumNodes,
      stack.count < Self.maximumDepth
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
    guard node.text.utf8.count + string.utf8.count <= Self.maximumTextBytes else {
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
