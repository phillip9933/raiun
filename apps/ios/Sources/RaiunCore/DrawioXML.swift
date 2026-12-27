import Foundation
import zlib

#if canImport(FoundationXML)
  import FoundationXML
#endif

final class DrawioNode {
  let name: String
  let attributes: [String: String]
  var children: [DrawioNode] = []
  var text = ""

  init(name: String, attributes: [String: String]) {
    self.name = name
    self.attributes = attributes
  }
}

enum DrawioXML {
  private static let declaration =
    #"^<\?xml\s+version\s*=\s*(['"])1\.0\1(?:\s+encoding\s*=\s*(['"])[uU][tT][fF]-8\2)?"#
    + #"(?:\s+standalone\s*=\s*(['"])(?:yes|no)\3)?\s*\?>"#

  static func read(_ data: Data) throws -> DrawioNode {
    // Fix the encoding before scanning declaration tokens, including in compressed pages.
    guard (1...DrawioScene.maximumBytes).contains(data.count),
      var text = String(data: data, encoding: .utf8),
      !text.utf8.contains(0), !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY")
    else { throw DrawioSceneError.invalidDrawing }
    if text.first == "\u{FEFF}" { text.removeFirst() }
    if let range = text.range(of: declaration, options: .regularExpression) {
      text.removeSubrange(range)
    }
    // Reject declarations we cannot canonicalize rather than letting the XML parser
    // choose an alternate encoding for the same bytes.
    let afterTarget = text.dropFirst(5).utf8.first
    if text.hasPrefix("<?xml"), afterTarget.map({ [9, 10, 13, 32, 63].contains($0) }) ?? true {
      throw DrawioSceneError.invalidDrawing
    }
    let delegate = DrawioXMLDelegate()
    let parser = XMLParser(data: Data(text.utf8))
    parser.shouldProcessNamespaces = true
    parser.shouldResolveExternalEntities = false
    parser.delegate = delegate
    guard parser.parse(), !delegate.failed, delegate.stack.isEmpty, let root = delegate.root
    else { throw DrawioSceneError.invalidDrawing }
    return root
  }

  static func inflatePage(_ body: String) throws -> Data {
    let base64 = Data(body.utf8.filter { ![9, 10, 13, 32].contains($0) })
    guard !base64.isEmpty, base64.count.isMultiple(of: 4),
      let compressed = Data(base64Encoded: base64), !compressed.isEmpty
    else { throw DrawioSceneError.invalidDrawing }

    var stream = z_stream()
    let rawWindowBits: Int32 = -15
    guard
      inflateInit2_(&stream, rawWindowBits, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
        == Z_OK
    else { throw DrawioSceneError.invalidDrawing }
    defer { inflateEnd(&stream) }
    let inflated: Data = try compressed.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
      stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
      stream.avail_in = uInt(input.count)
      defer { stream.next_in = nil }
      return try readBlocks(stream: &stream)
    }
    // Draw.io compresses encodeURIComponent(XML), which preserves '+' when decoded.
    guard let encoded = String(data: inflated, encoding: .utf8),
      let decoded = encoded.removingPercentEncoding
    else { throw DrawioSceneError.invalidDrawing }
    return Data(decoded.utf8)
  }

  private static func readBlocks(stream: inout z_stream) throws -> Data {
    let blockBytes = 16 * 1_024
    var bytes = Data()
    var buffer = [UInt8](repeating: 0, count: blockBytes)
    while true {
      let status = buffer.withUnsafeMutableBufferPointer { output in
        stream.next_out = output.baseAddress
        stream.avail_out = uInt(output.count)
        defer { stream.next_out = nil }
        return zlib.inflate(&stream, Z_NO_FLUSH)
      }
      let count = blockBytes - Int(stream.avail_out)
      guard status == Z_STREAM_END || (status == Z_OK && count > 0),
        count <= DrawioScene.maximumBytes - bytes.count
      else { throw DrawioSceneError.invalidDrawing }
      bytes.append(contentsOf: buffer.prefix(count))
      if status == Z_STREAM_END {
        guard stream.avail_in == 0 else { throw DrawioSceneError.invalidDrawing }
        return bytes
      }
    }
  }
}

private final class DrawioXMLDelegate: NSObject, XMLParserDelegate {
  private static let maximumDepth = 24
  private static let maximumNodes = 4_096
  private static let maximumAttributes = 64
  private(set) var root: DrawioNode?
  private(set) var stack: [DrawioNode] = []
  private(set) var failed = false
  private var nodes = 0

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
    qualifiedName: String?, attributes: [String: String]
  ) {
    nodes += 1
    guard nodes <= Self.maximumNodes, stack.count < Self.maximumDepth,
      (namespaceURI ?? "").isEmpty, attributes.count <= Self.maximumAttributes
    else { return reject(parser) }
    let node = DrawioNode(name: elementName, attributes: attributes)
    if let parent = stack.last {
      parent.children.append(node)
    } else {
      guard root == nil else { return reject(parser) }
      root = node
    }
    stack.append(node)
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    if let node = stack.last, node.name == "diagram" { node.text.append(string) }
  }

  func parser(_ parser: XMLParser, foundCDATA data: Data) {
    guard let text = String(data: data, encoding: .utf8) else { return reject(parser) }
    self.parser(parser, foundCharacters: text)
  }

  func parser(
    _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
    qualifiedName: String?
  ) {
    guard stack.last?.name == elementName else { return reject(parser) }
    stack.removeLast()
  }

  func parser(
    _ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?
  ) {
    reject(parser)
  }

  func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?)
    -> Data?
  {
    reject(parser)
    return nil
  }

  func parser(_ parser: XMLParser, parseErrorOccurred parseError: any Error) {
    failed = true
  }

  private func reject(_ parser: XMLParser) {
    failed = true
    parser.abortParsing()
  }
}
