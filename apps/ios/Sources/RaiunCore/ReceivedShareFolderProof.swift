import Foundation

/// Revalidates the selected remote resource before sending any authenticated DAV requests.
struct ReceivedShareFolderProof {
  typealias Location = ReceivedShareDAV.Location
  private typealias Facet = ReceivedSharesClient.Facet
  private typealias Parent = ReceivedSharesClient.Parent

  private static let graphPageBytes = 1_024 * 1_024
  private static let mountInventoryBytes = 16 * graphPageBytes
  private static let maximumMountPages = 32
  private static let maximumMounts = 10_000
  private static let contentAction = "libre.graph/driveItem/content/read"
  private static let browseAction = "libre.graph/driveItem/children/read"
  private static let uploadAction = "libre.graph/driveItem/upload/create"
  private static let effectiveActions = "@libre.graph.permissions.actions.allowedValues"

  let client: ReceivedSharesClient
  let policy: EndpointPolicy

  func requireOrdinaryRoot(
    driveID: String, remoteID: String, discoveryURL: Data?, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws {
    let root = try await resolveRoot(
      driveID: driveID, remoteID: remoteID, discoveryURL: discoveryURL,
      authorization: authorization, requireCurrent: requireCurrent)
    try await requireCollection(
      Location(url: root.url, id: Data(remoteID.utf8)), authorization: authorization,
      requireCurrent: requireCurrent)
  }

  func browse(
    driveID: String, remoteID: String, discoveryURL: Data?, trail: [Location],
    verifyEveryParent: Bool, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> (trail: [Location], entries: [ReceivedShareDAV.Entry], rootAllowsUpload: Bool) {
    let resolved = try await resolveRoot(
      driveID: driveID, remoteID: remoteID, discoveryURL: discoveryURL,
      authorization: authorization, requireCurrent: requireCurrent)
    let root = Location(url: resolved.url, id: Data(remoteID.utf8))
    if let pinnedRoot = trail.first, !pinnedRoot.matches(root) {
      throw CloudError.http(404)
    }
    var parent = root
    try await requireCollection(
      parent, authorization: authorization, requireCurrent: requireCurrent)
    for (index, location) in trail.dropFirst().enumerated() {
      try policy.sameOrigin(location.url)
      try policy.refuseVault(location.url)
      guard ReceivedShareDAV.isChild(location.url, of: parent.url) else {
        throw CloudError.http(404)
      }
      if verifyEveryParent || index == trail.count - 2 {
        // A cached child may have moved or been replaced since its parent was displayed.
        let entries = try await readChildren(
          parent, authorization: authorization, requireCurrent: requireCurrent)
        guard entries.contains(where: { $0.isFolder && $0.location.matches(location) }) else {
          throw CloudError.http(404)
        }
      }
      try await requireCollection(
        location, authorization: authorization, requireCurrent: requireCurrent)
      parent = location
    }
    let items = try await readChildren(
      parent, authorization: authorization, requireCurrent: requireCurrent)
    return (trail.isEmpty ? [root] : trail, items, resolved.allowsUpload)
  }

  func folderAllowsUpload(
    _ location: Location, driveID: String, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> Bool {
    let remoteID = String(decoding: location.id, as: UTF8.self)
    let item = try await folderItem(
      driveID: driveID, remoteID: remoteID, authorization: authorization,
      requireCurrent: requireCurrent)
    if let advertised = item.webDavUrl {
      let address = try davURL(advertised, driveID: driveID, remoteID: remoteID)
      guard ReceivedShareDAV.samePath(address, location.url) else {
        throw CloudError.invalidResponse
      }
    }
    return item.allowsUpload
  }

  func requireFileRead(
    _ location: Location, driveID: String, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws {
    let remoteID = String(decoding: location.id, as: UTF8.self)
    let url = try itemEndpoint(driveID: driveID, remoteID: remoteID)
    let response = try await readCurrent(
      url, authorization: authorization, maximumBytes: Self.graphPageBytes,
      requireCurrent: requireCurrent)
    let item = try decode(Item.self, from: response.body)
    guard exact(item.id, remoteID), item.file != nil, item.folder == nil, item.deleted == nil,
      item.parentReference?.driveId.map({ sameDrive($0, driveID) }) ?? true
    else { throw CloudError.http(404) }
    guard item.actions?.contains(where: { exact($0, Self.contentAction) }) == true else {
      throw CloudError.http(403)
    }
    if let advertised = item.webDavUrl {
      let address = try davURL(advertised, driveID: driveID, remoteID: remoteID)
      guard ReceivedShareDAV.samePath(address, location.url) else {
        throw CloudError.invalidResponse
      }
    }
  }

  private func resolveRoot(
    driveID: String, remoteID: String, discoveryURL: Data?, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> (url: URL, allowsUpload: Bool) {
    let item = try await folderItem(
      driveID: driveID, remoteID: remoteID, authorization: authorization,
      requireCurrent: requireCurrent)
    var root = try item.webDavUrl.map { try davURL($0, driveID: driveID, remoteID: remoteID) }
    if let discoveryURL {
      let advertised = try davURL(
        String(decoding: discoveryURL, as: UTF8.self), driveID: driveID, remoteID: remoteID)
      if let root, !ReceivedShareDAV.samePath(root, advertised) {
        throw CloudError.invalidResponse
      }
      root = root ?? advertised
    }
    if root == nil {
      root = try await mountedURL(
        driveID: driveID, remoteID: remoteID, authorization: authorization,
        requireCurrent: requireCurrent)
    }
    guard let root else { throw CloudError.invalidResponse }

    return (root, item.allowsUpload)
  }

  private func folderItem(
    driveID: String, remoteID: String, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> Item {
    let route = try itemEndpoint(driveID: driveID, remoteID: remoteID)
    let response = try await readCurrent(
      route, authorization: authorization, maximumBytes: Self.graphPageBytes,
      requireCurrent: requireCurrent)
    let item = try decode(Item.self, from: response.body)
    guard exact(item.id, remoteID), item.folder != nil, item.file == nil, item.deleted == nil,
      item.parentReference?.driveId.map({ sameDrive($0, driveID) }) ?? true
    else { throw CloudError.http(404) }
    guard item.actions?.contains(where: { exact($0, Self.browseAction) }) == true else {
      throw CloudError.http(403)
    }
    return item
  }

  private func requireCollection(
    _ location: Location, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws {
    let proof = try await readCurrent(
      location.url, authorization: authorization, depth: "0", maximumBytes: Self.graphPageBytes,
      requireCurrent: requireCurrent)
    _ = try ReceivedShareDAV.entries(
      proof.body, root: location.url, ownID: location.id, policy: policy, includesChildren: false)
  }

  private func readChildren(
    _ location: Location, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> [ReceivedShareDAV.Entry] {
    let listing = try await readCurrent(
      location.url, authorization: authorization, depth: "1",
      maximumBytes: ReceivedShareDAV.maximumBytes, requireCurrent: requireCurrent)
    return try ReceivedShareDAV.entries(
      listing.body, root: location.url, ownID: location.id, policy: policy, includesChildren: true)
  }

  func itemEndpoint(driveID: String, remoteID: String) throws -> URL {
    let drives = policy.server.appendingPathComponent("graph/v1.0/drives")
    guard var parts = URLComponents(url: drives, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    let drive = try encodedID(driveID)
    let item = try encodedID(remoteID)
    parts.percentEncodedPath += "/\(drive)/items/\(item)"
    parts.queryItems = [URLQueryItem(name: "$select", value: Self.effectiveActions)]
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    try policy.sameOrigin(url, allowQuery: true)
    return url
  }

  private func mountedURL(
    driveID: String, remoteID: String, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> URL? {
    let drives = policy.server.appendingPathComponent("graph/v1beta1/me/drives")
    guard var parts = URLComponents(url: drives, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    let path = Data(parts.percentEncodedPath.utf8)
    parts.queryItems = [URLQueryItem(name: "$filter", value: "driveType eq mountpoint")]
    guard let initial = parts.url else { throw CloudError.invalidEndpoint }
    var next: URL? = initial
    var visited = Set<Data>()
    var mounts = Set<Data>()
    var remaining = Self.mountInventoryBytes
    var target: URL?
    while let url = next {
      try policy.sameOrigin(url, allowQuery: true)
      guard
        URLComponents(url: url, resolvingAgainstBaseURL: false)
          .map({ Data($0.percentEncodedPath.utf8) }) == path,
        visited.insert(Data(url.absoluteString.utf8)).inserted
      else { throw CloudError.invalidResponse }
      guard visited.count <= Self.maximumMountPages, remaining > 0 else {
        throw CloudError.responseTooLarge
      }
      let response = try await readCurrent(
        url, authorization: authorization, maximumBytes: min(remaining, Self.graphPageBytes),
        requireCurrent: requireCurrent)
      remaining -= response.body.count
      let page = try decode(MountPage.self, from: response.body)
      guard page.value.count <= Self.maximumMounts - mounts.count else {
        throw CloudError.responseTooLarge
      }
      for mount in page.value {
        try Task.checkCancellation()
        guard !mount.id.isEmpty, mounts.insert(Data(mount.id.utf8)).inserted else {
          throw CloudError.invalidResponse
        }
        guard mount.driveType == "mountpoint", let root = mount.root, root.deleted == nil,
          let remote = root.remoteItem, exact(remote.id, remoteID)
        else { continue }
        guard target == nil, let address = remote.webDavUrl,
          root.id.map({ exact($0, mount.id) }) ?? true,
          remote.folder != nil, remote.file == nil, remote.deleted == nil,
          let rootDrive = remote.rootId ?? remote.parentReference?.driveId,
          sameDrive(rootDrive, driveID),
          remote.parentReference?.driveId.map({ sameDrive($0, driveID) }) ?? true
        else { throw CloudError.invalidResponse }
        target = try davURL(address, driveID: driveID, remoteID: remoteID)
      }
      next = try ReceivedSharesClient.nextPage(page.nextLink, relativeTo: url)
    }
    return target
  }

  private func davURL(_ raw: String, driveID: String, remoteID: String) throws -> URL {
    guard (1...ReceivedShareDAV.maximumLocationBytes).contains(raw.utf8.count),
      let url = URL(string: raw), exact(url.absoluteString, raw)
    else { throw CloudError.invalidEndpoint }
    try policy.sameOrigin(url)
    try policy.refuseVault(url)
    let prefix = policy.server.appendingPathComponent("dav/spaces").cloudPathSegments
    let path = url.cloudPathSegments
    guard path.count > prefix.count,
      zip(path, prefix).allSatisfy({ exact($0.0, $0.1) }),
      sameDrive(path[prefix.count], driveID)
        || (path.count == prefix.count + 1 && exact(path[prefix.count], remoteID))
    else { throw CloudError.invalidEndpoint }
    return url
  }

  func readCurrent(
    _ url: URL, authorization: String, depth: String? = nil, maximumBytes: Int,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> HTTPResponse {
    try await requireCurrent()
    try Task.checkCancellation()
    let response = try await client.read(
      url, authorization: authorization, depth: depth, maximumBytes: maximumBytes)
    try await requireCurrent()
    try Task.checkCancellation()
    return response
  }

  private func encodedID(_ value: String) throws -> String {
    try EndpointPolicy.validateName(value)
    let allowed = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~$!")
    guard (1...4_096).contains(value.utf8.count), !value.contains("%"),
      let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed)
    else { throw CloudError.invalidResponse }
    return encoded
  }

  private func decode<T: Decodable>(_ type: T.Type, from body: Data) throws -> T {
    do {
      return try JSONDecoder().decode(type, from: body)
    } catch { throw CloudError.invalidResponse }
  }

  /// Discovery can carry the root resource suffix while stable Graph carries the storage identity.
  private func sameDrive(_ lhs: String, _ rhs: String) -> Bool {
    let left = lhs.split(separator: "!", omittingEmptySubsequences: false)
    let right = rhs.split(separator: "!", omittingEmptySubsequences: false)
    guard (1...2).contains(left.count), (1...2).contains(right.count),
      left.allSatisfy({ !$0.isEmpty }), right.allSatisfy({ !$0.isEmpty }),
      let leftStorage = left.first, let rightStorage = right.first,
      leftStorage.utf8.elementsEqual(rightStorage.utf8)
    else { return false }
    return left.count != right.count || exact(lhs, rhs)
  }

  private func exact(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf8.elementsEqual(rhs.utf8)
  }

  private struct Item: Decodable {
    let id: String
    let folder: Facet?
    let file: Facet?
    let deleted: Facet?
    let webDavUrl: String?
    let parentReference: Parent?
    let actions: [String]?

    var allowsUpload: Bool {
      actions?.contains(where: { $0.utf8.elementsEqual(ReceivedShareFolderProof.uploadAction.utf8) }
      )
        == true
    }

    enum CodingKeys: String, CodingKey {
      case id, folder, file, deleted, webDavUrl, parentReference
      case actions = "@libre.graph.permissions.actions.allowedValues"
    }
  }

  private struct MountPage: Decodable {
    let value: [Mount]
    let nextLink: String?

    enum CodingKeys: String, CodingKey {
      case value
      case nextLink = "@odata.nextLink"
    }
  }

  private struct Mount: Decodable {
    let id: String
    let driveType: String?
    let root: Root?
  }

  private struct Root: Decodable {
    let id: String?
    let deleted: Facet?
    let remoteItem: Remote?
  }

  private struct Remote: Decodable {
    let id: String
    let folder: Facet?
    let file: Facet?
    let deleted: Facet?
    let webDavUrl: String?
    let rootId: String?
    let parentReference: Parent?
  }
}
