import Foundation

private final class XMLNode {
  let name: String
  let namespace: String
  var text = ""
  var children: [XMLNode] = []
  init(_ name: String, _ namespace: String) {
    self.name = name
    self.namespace = namespace
  }
  func direct(_ name: String, _ namespace: String = "DAV:") -> [XMLNode] {
    children.filter { $0.name == name && $0.namespace == namespace }
  }
  func only(_ name: String, _ namespace: String = "DAV:") throws -> XMLNode {
    let matches = direct(name, namespace)
    guard matches.count == 1 else { throw CloudError.invalidResponse }
    return matches[0]
  }
}

private final class BoundedXML: NSObject, XMLParserDelegate {
  var root: XMLNode?
  var stack: [XMLNode] = []
  var failed = false
  var nodes = 0
  var cancelled = false

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
    qualifiedName qName: String?, attributes attributeDict: [String: String]
  ) {
    nodes += 1
    if Task.isCancelled {
      cancelled = true
      reject(parser)
      return
    }
    guard nodes <= 200_000, stack.count < 32 else {
      reject(parser)
      return
    }
    let node = XMLNode(elementName, namespaceURI ?? "")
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
    guard let node = stack.last, node.text.utf8.count + string.utf8.count <= 1_048_576 else {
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
    qualifiedName: String?
  ) {
    guard stack.last?.name == elementName else {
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

  private func reject(_ parser: XMLParser) {
    failed = true
    parser.abortParsing()
  }
}

enum DavMultistatus {
  static let maximumBytes = 16 * 1_024 * 1_024

  static func parse(
    _ data: Data, requested: URL, root: URL, policy: EndpointPolicy,
    children: Bool, expectedID: String? = nil, requireOrdinaryMetadata: Bool = false,
    graphRootID: String? = nil, requireExactSelf: Bool = false,
    encryptedFoldersOnly: Bool = false, completeInventory: Bool = false,
    allowEquivalentSelfEncoding: Bool = false,
    inspectChecksums: ((CloudItem, [String: String]) throws -> Void)? = nil
  ) throws -> [CloudItem] {
    try Task.checkCancellation()
    guard data.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard let text = String(data: data, encoding: .utf8),
      !text.localizedCaseInsensitiveContains("<!DOCTYPE"),
      !text.localizedCaseInsensitiveContains("<!ENTITY")
    else { throw CloudError.invalidResponse }
    let delegate = BoundedXML()
    let parser = XMLParser(data: data)
    parser.shouldProcessNamespaces = true
    parser.shouldResolveExternalEntities = false
    parser.delegate = delegate
    let parsed = parser.parse()
    if delegate.cancelled { throw CancellationError() }
    guard parsed, !delegate.failed, delegate.stack.isEmpty,
      let document = delegate.root, document.name == "multistatus", document.namespace == "DAV:",
      document.children.allSatisfy({ $0.name == "response" && $0.namespace == "DAV:" })
    else { throw CloudError.invalidResponse }
    var result: [CloudItem] = []
    var paths = Set<String>()
    var ids = Set<String>()
    var checksumIDs = Set<Data>()
    var foundSelf = false
    for response in document.children {
      try Task.checkCancellation()
      let href = try response.only("href").text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let url = URL(string: href, relativeTo: requested)?.absoluteURL else {
        throw CloudError.invalidResponse
      }
      // Vault paths are excluded, but are still checked for origin, traversal and depth first.
      try policy.sameOrigin(url)
      let requestedParts = requested.cloudPathSegments
      let parts = url.cloudPathSegments
      let isSelf: Bool
      if requireExactSelf {
        // A server can percent-escape DAV resource-ID punctuation in XML hrefs.
        isSelf =
          EncryptedRootMetadata.sameCollection(url, requested)
          || (allowEquivalentSelfEncoding && parts.count == requestedParts.count
            && zip(parts, requestedParts).allSatisfy { $0.0.utf8.elementsEqual($0.1.utf8) })
      } else {
        isSelf = parts == requestedParts
      }
      guard
        isSelf
          || (children && parts.count == requestedParts.count + 1
            && Array(parts.prefix(requestedParts.count)) == requestedParts),
        paths.insert(parts.joined(separator: "/")).inserted
      else { throw CloudError.invalidResponse }
      if completeInventory {
        let statuses = response.direct("status")
        guard statuses.count <= 1,
          try statuses.first.map({ try statusCode($0.text) == 200 }) ?? true,
          isSelf || EncryptedRootMetadata.sameCollection(url.deletingLastPathComponent(), requested)
        else { throw CloudError.invalidResponse }
      }
      let properties = try successfulProperties(response)
      if requireOrdinaryMetadata || inspectChecksums != nil || completeInventory {
        try requireMarkerEvidence(response)
      }
      let resourceType = try required(properties, "resourcetype")
      let collections = resourceType.direct("collection")
      guard collections.count <= 1 else { throw CloudError.invalidResponse }
      let folder = collections.count == 1
      if completeInventory {
        guard resourceType.children.count == collections.count, folder || !url.hasDirectoryPath
        else { throw CloudError.invalidResponse }
      }
      let id =
        optional(properties, "fileid", "http://owncloud.org/ns")
        ?? optional(properties, "id", "http://owncloud.org/ns")
      guard let id, !id.isEmpty else { throw CloudError.invalidResponse }
      let unique =
        inspectChecksums == nil
        ? ids.insert(id).inserted : checksumIDs.insert(Data(id.utf8)).inserted
      guard unique else { throw CloudError.invalidResponse }
      let name = optional(properties, "name", "http://owncloud.org/ns") ?? url.lastPathComponent
      if completeInventory, !isSelf || !children {
        guard name.utf8.elementsEqual(url.lastPathComponent.utf8) else {
          throw CloudError.invalidResponse
        }
      }
      let contentType = optional(properties, "getcontenttype")
      let encrypted =
        contentType?.caseInsensitiveCompare(
          "application/vnd.opencloud.vault") == .orderedSame
        || (completeInventory
          && contentType.flatMap(mediaType) == "application/vnd.opencloud.vault")
        || !(optional(properties, "integrity-id", "ocrclone") ?? "").isEmpty
        || name.lowercased().hasSuffix(".vault")
        || parts.contains(where: { $0.lowercased().hasSuffix(".vault") })
      if isSelf {
        let exactID = expectedID.map { id.utf8.elementsEqual($0.utf8) } ?? true
        let rootAlias =
          !exactID && folder
          && matchesGraphRootAlias(
            id, graphRootID: graphRootID, requested: requestedParts, returned: parts,
            root: root.cloudPathSegments)
        guard !foundSelf, folder || !children, exactID || rootAlias else {
          throw CloudError.invalidResponse
        }
        foundSelf = true
        guard !encrypted else { throw CloudError.vaultUnsupported }
      } else if encrypted, completeInventory {
        // Preserve occupancy without giving the caller a usable vault item or version.
        result.append(
          CloudItem(
            id: id, name: name, url: url, isFolder: folder, size: nil, modifiedAt: nil,
            etag: nil, isEncryptedBoundary: true))
        continue
      } else if encryptedFoldersOnly {
        guard encrypted, folder else { continue }
        guard EncryptedRootMetadata.sameCollection(url.deletingLastPathComponent(), requested),
          !url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw CloudError.invalidResponse }
        try policy.vaultFolderResource(url, in: url, ordinarySpaceRoot: root)
        result.append(
          CloudItem(
            id: id, name: url.lastPathComponent, url: url, isFolder: true, size: nil,
            modifiedAt: nil, etag: nil, isEncryptedBoundary: true))
        continue
      } else if encrypted {
        if requireOrdinaryMetadata { throw OrdinaryPlacementError.encryptedTree }
        continue
      }
      try policy.resource(url, in: root)
      let sizeText =
        optional(properties, "getcontentlength")
        ?? optional(properties, "size", "http://owncloud.org/ns")
      let size = sizeText.flatMap(Int64.init)
      guard completeInventory || folder || (size.map { $0 >= 0 } == true) else {
        throw CloudError.invalidResponse
      }
      try EndpointPolicy.validateName(name)
      let item = CloudItem(
        id: id, name: name, url: url, isFolder: folder, size: folder ? nil : size,
        modifiedAt: optional(properties, "getlastmodified").flatMap(httpDate),
        etag: optional(properties, "getetag"),
        permissions: optional(properties, "permissions", "http://owncloud.org/ns"),
        listedContentType: contentType.flatMap(mediaType),
        listedCreationDate: creationDate(properties["DAV:|creationdate"]))
      if !children || !isSelf {
        if let inspectChecksums, !folder {
          try inspectChecksums(item, checksums(response))
        }
        result.append(item)
      }
    }
    guard foundSelf else { throw CloudError.invalidResponse }
    return result
  }

  /// Only an explicit duplicate check reads checksum hints. Never store them on CloudItem.
  private static func checksums(_ response: XMLNode) throws -> [String: String] {
    let namespace = "http://owncloud.org/ns"
    var seen = false
    var result: [String: String] = [:]
    for stat in response.direct("propstat") {
      for property in try stat.only("prop").direct("checksums", namespace) {
        guard !seen, property.text.allSatisfy(\.isWhitespace), property.children.count <= 32
        else { throw CloudError.invalidResponse }
        seen = true
        let code = try statusCode(stat.only("status").text)
        if code == 404 {
          guard property.children.isEmpty else { throw CloudError.invalidResponse }
          continue
        }
        guard code == 200 else { throw CloudError.http(code) }
        for entry in property.children {
          guard entry.namespace == namespace, entry.name == "checksum", entry.children.isEmpty,
            entry.text.utf8.count <= 4_096
          else { throw CloudError.invalidResponse }
          let tokens = entry.text.split(whereSeparator: \.isWhitespace)
          if tokens.isEmpty { continue }
          for token in tokens {
            let parts = token.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              parts[0].allSatisfy({
                $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0))
              })
            else { throw CloudError.invalidResponse }
            let algorithm: String
            let length: Int
            switch parts[0].uppercased() {
            case "SHA256", "SHA-256": (algorithm, length) = ("SHA-256", 64)
            case "SHA1", "SHA-1": (algorithm, length) = ("SHA-1", 40)
            case "MD5": (algorithm, length) = ("MD5", 32)
            default: continue
            }
            guard parts[1].utf8.count == length,
              parts[1].allSatisfy({ $0.isASCII && $0.isHexDigit })
            else { throw CloudError.invalidResponse }
            let digest = parts[1].lowercased()
            if let previous = result[algorithm], previous != digest {
              throw CloudError.invalidResponse
            }
            result[algorithm] = digest
          }
        }
      }
    }
    return result
  }

  /// Graph omits the repeated opaque root ID. Reva's DAV fileid includes it.
  private static func matchesGraphRootAlias(
    _ id: String, graphRootID: String?, requested: [String], returned: [String], root: [String]
  ) -> Bool {
    guard let graphRootID,
      requested.count == root.count, returned.count == root.count,
      zip(requested, root).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) }),
      zip(returned, root).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) })
    else { return false }
    return EndpointPolicy.matchesRepeatedDAVSpaceRootID(
      id, graphRootID: graphRootID, rootPathComponent: root.last)
  }

  /// An absent marker must be explicitly reported as absent, not lost to an omitted
  /// or failed property response. Ordinary browsing retains its existing filtering policy.
  private static func requireMarkerEvidence(_ response: XMLNode) throws {
    for (name, namespace) in [("getcontenttype", "DAV:"), ("integrity-id", "ocrclone")] {
      var codes: [Int] = []
      for stat in response.direct("propstat") {
        for property in try stat.only("prop").direct(name, namespace) {
          guard property.children.isEmpty else { throw OrdinaryPlacementError.unverifiedMetadata }
          let code = try statusCode(stat.only("status").text)
          guard code != 404 || property.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          else {
            throw OrdinaryPlacementError.unverifiedMetadata
          }
          codes.append(code)
        }
      }
      guard codes.count == 1, codes[0] == 200 || codes[0] == 404 else {
        throw OrdinaryPlacementError.unverifiedMetadata
      }
    }
  }

  private static func successfulProperties(_ response: XMLNode) throws -> [String: XMLNode] {
    if let status = response.direct("status").first {
      let code = try statusCode(status.text)
      guard (200..<300).contains(code) else { throw CloudError.http(code) }
    }
    var result: [String: XMLNode] = [:]
    for stat in response.direct("propstat") {
      let code = try statusCode(stat.only("status").text)
      let prop = try stat.only("prop")
      guard code == 200 else { continue }
      for node in prop.children {
        let key = node.namespace + "|" + node.name
        let scalarProperties: Set<String> = [
          "DAV:|getcontentlength", "DAV:|getcontenttype", "DAV:|getetag", "DAV:|getlastmodified",
          "http://owncloud.org/ns|fileid", "http://owncloud.org/ns|id",
          "http://owncloud.org/ns|name",
          "http://owncloud.org/ns|size", "http://owncloud.org/ns|permissions",
          "ocrclone|integrity-id",
        ]
        if scalarProperties.contains(key), !node.children.isEmpty {
          throw CloudError.invalidResponse
        }
        guard result.updateValue(node, forKey: key) == nil else { throw CloudError.invalidResponse }
      }
    }
    return result
  }

  private static func statusCode(_ text: String) throws -> Int {
    let parts = text.split(whereSeparator: { $0.isWhitespace })
    guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let code = Int(parts[1]),
      (100...599).contains(code)
    else { throw CloudError.invalidResponse }
    return code
  }

  private static func required(_ props: [String: XMLNode], _ name: String) throws -> XMLNode {
    guard let value = props["DAV:|" + name] else { throw CloudError.invalidResponse }
    return value
  }

  private static func optional(
    _ props: [String: XMLNode], _ name: String, _ namespace: String = "DAV:"
  ) -> String? {
    props[namespace + "|" + name]?.text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func httpDate(_ text: String) -> Date? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter.date(from: text)
  }

  private static func mediaType(_ value: String) -> String? {
    let type = value.prefix { $0 != ";" }.trimmingCharacters(in: .whitespacesAndNewlines)
    let components = type.split(separator: "/", omittingEmptySubsequences: false)
    guard type.utf8.count <= 255, components.count == 2,
      components.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { $0 > 32 && $0 < 127 } })
    else { return nil }
    return type.lowercased()
  }

  private static func creationDate(_ property: XMLNode?) -> Date? {
    guard let property, property.children.isEmpty else { return nil }
    let text = property.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.utf8.count <= 64 else { return nil }
    return (try? Date.ISO8601FormatStyle().parse(text))
      ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
      ?? httpDate(text)
  }
}
