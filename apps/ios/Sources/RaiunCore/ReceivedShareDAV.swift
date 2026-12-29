import Foundation

/// The received-share DAV response must identify its own collection and immediate children.
enum ReceivedShareDAV {
  static let maximumBytes = 4 * 1_024 * 1_024
  static let maximumLocationBytes = 16_384
  private static let maximumRows = 500
  private static let fileIDKey = "http://owncloud.org/ns|fileid"
  private static let contentTypeKey = "DAV:|getcontenttype"
  private static let integrityIDKey = "ocrclone|integrity-id"
  private static let vaultMediaType = "application/vnd.opencloud.vault"
  static let properties = """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone"><d:prop>
    <d:resourcetype/><d:getcontentlength/><d:getcontenttype/><d:getetag/>
    <oc:fileid/><v:integrity-id/>
    </d:prop></d:propfind>
    """

  struct Location: Sendable {
    let url: URL
    let id: Data

    func matches(_ other: Location) -> Bool {
      id == other.id && ReceivedShareDAV.samePath(url, other.url)
    }
  }

  struct Entry: Sendable {
    let location: Location
    let name: String
    let isFolder: Bool
    let size: Int64?
    let mediaType: String?
    let etag: String?
  }

  /// An exact Depth 0 proof. The server must return only the requested resource.
  static func subject(_ data: Data, at target: URL, policy: EndpointPolicy) throws -> Entry {
    let document = try multistatus(data)
    guard document.children.count == 1, let response = document.children.first else {
      throw CloudError.invalidResponse
    }
    let url = try href(response, root: target)
    try policy.sameOrigin(url)
    try policy.refuseVault(url)
    guard samePath(url, target) else { throw CloudError.invalidResponse }
    let item = try resource(response)
    guard !item.encrypted else { throw CloudError.vaultUnsupported }
    return Entry(
      location: Location(url: target, id: item.id), name: target.lastPathComponent,
      isFolder: item.isFolder, size: item.size, mediaType: item.mediaType, etag: item.etag)
  }

  static func entries(
    _ data: Data, root: URL, ownID: Data, policy: EndpointPolicy, includesChildren: Bool
  ) throws -> [Entry] {
    let document = try multistatus(data)
    guard document.children.count <= maximumRows + 1 else { throw CloudError.responseTooLarge }
    var ownCollection = false
    var paths = Set<[Data]>()
    var ids = Set<Data>()
    var items: [Entry] = []
    let rootPath = parts(root)
    for response in document.children {
      try Task.checkCancellation()
      let url = try href(response, root: root)
      try policy.sameOrigin(url)
      let path = parts(url)
      let isSelf = path == rootPath
      guard
        isSelf
          || (includesChildren && isChild(path, of: rootPath)),
        paths.insert(path).inserted
      else { throw CloudError.invalidResponse }

      let item = try resource(response)
      guard ids.insert(item.id).inserted else { throw CloudError.invalidResponse }
      let name = url.lastPathComponent
      let encrypted = item.encrypted || name.lowercased().hasSuffix(".vault")
      if isSelf {
        guard item.isFolder, item.id == ownID else { throw CloudError.http(404) }
        guard !encrypted else { throw CloudError.vaultUnsupported }
        ownCollection = true
      } else if !encrypted {
        try EndpointPolicy.validateName(name)
        items.append(
          Entry(
            location: Location(url: url, id: item.id), name: name, isFolder: item.isFolder,
            size: item.size, mediaType: item.mediaType, etag: item.etag))
      }
    }
    guard ownCollection else { throw CloudError.invalidResponse }
    return items
  }

  private static func multistatus(_ data: Data) throws -> SearchXMLNode {
    guard data.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard !data.contains(0) else { throw CloudError.invalidResponse }
    let document = try SearchXML.document(data)
    guard document.name == "multistatus", document.namespace == "DAV:" else {
      throw CloudError.invalidResponse
    }
    try document.requireWhitespace()
    return document
  }

  static func samePath(_ lhs: URL, _ rhs: URL) -> Bool {
    parts(lhs) == parts(rhs)
  }

  static func isChild(_ url: URL, of parent: URL) -> Bool {
    isChild(parts(url), of: parts(parent))
  }

  private static func isChild(_ path: [Data], of parent: [Data]) -> Bool {
    path.count == parent.count + 1 && path.dropLast().elementsEqual(parent)
  }

  private static func parts(_ url: URL) -> [Data] {
    url.cloudPathSegments.map { Data($0.utf8) }
  }

  private static func href(_ response: SearchXMLNode, root: URL) throws -> URL {
    guard response.name == "response", response.namespace == "DAV:",
      response.children.allSatisfy({
        $0.namespace == "DAV:" && ["href", "propstat", "status"].contains($0.name)
      })
    else { throw CloudError.invalidResponse }
    try response.requireWhitespace()
    let href = try response.only("href")
    let path = href.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard href.children.isEmpty, !path.isEmpty,
      !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      let reference = URLComponents(string: path),
      reference.url?.absoluteString.utf8.elementsEqual(
        path.utf8) == true
    else { throw CloudError.invalidResponse }
    if reference.scheme != nil, let url = reference.url { return url }
    guard path.hasPrefix("/"), reference.host == nil, reference.query == nil,
      reference.fragment == nil, !path.hasPrefix("//"),
      var components = URLComponents(url: root, resolvingAgainstBaseURL: false)
    else { throw CloudError.invalidResponse }
    // Assign the path directly so URL resolution cannot erase a traversal segment.
    components.percentEncodedPath = reference.percentEncodedPath
    guard let result = components.url else { throw CloudError.invalidResponse }
    return result
  }

  private static func resource(_ response: SearchXMLNode) throws -> Resource {
    let properties = try EncryptedRootMetadata.values(response)
    guard let fileID = properties[fileIDKey], fileID.children.isEmpty,
      (1...4_096).contains(fileID.text.utf8.count),
      !fileID.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !fileID.text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      let type = properties["DAV:|resourcetype"]
    else { throw CloudError.invalidResponse }
    try type.requireWhitespace()
    let isFolder = !type.children.isEmpty
    if isFolder {
      let collection = try type.only("collection")
      guard type.children.count == 1, collection.children.isEmpty else {
        throw CloudError.invalidResponse
      }
      try collection.requireWhitespace()
    }
    let markerKeys = try response.direct("propstat").flatMap { stat in
      try stat.only("prop").children.map { $0.namespace + "|" + $0.name }
    }
    let contentType = properties[contentTypeKey]
    let integrityID = properties[integrityIDKey]
    guard markerKeys.contains(contentTypeKey), markerKeys.contains(integrityIDKey),
      contentType?.children.isEmpty ?? true, integrityID?.children.isEmpty ?? true
    else { throw CloudError.invalidResponse }
    let mediaType = contentType?.text.split(separator: ";", maxSplits: 1).first?
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let encrypted =
      mediaType == vaultMediaType
      || !(integrityID?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
    let length = properties["DAV:|getcontentlength"]
    let size = length.flatMap { Int64($0.text) }
    if !isFolder, !encrypted {
      guard let length, length.children.isEmpty, let size, size >= 0 else {
        throw CloudError.invalidResponse
      }
    }
    let etag = properties["DAV:|getetag"]
    return Resource(
      id: Data(fileID.text.utf8), isFolder: isFolder, encrypted: encrypted,
      size: isFolder ? nil : size, mediaType: mediaType,
      etag: etag?.children.isEmpty == true ? etag?.text : nil)
  }

  private struct Resource {
    let id: Data
    let isFolder: Bool
    let encrypted: Bool
    let size: Int64?
    let mediaType: String?
    let etag: String?
  }
}
