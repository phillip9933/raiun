import Foundation

/// Proof for a received file that has no admitted received-folder browse handle.
struct ReceivedShareDirectFileProof {
  let graph: ReceivedShareFolderProof
  let policy: EndpointPolicy

  struct Result: Sendable {
    let version: ReceivedShareFileVersion
    let ancestors: [ReceivedShareDAV.Location]
  }

  func resolve(
    driveID: String, remoteID: String, discoveryURL: Data?, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> Result {
    let drive = try Drive(driveID: driveID, itemID: remoteID)
    let url = try graph.itemEndpoint(driveID: driveID, remoteID: remoteID)
    let response = try await graph.readCurrent(
      url, authorization: authorization, maximumBytes: 1_024 * 1_024,
      requireCurrent: requireCurrent)
    let item = try decode(response.body, remoteID: remoteID, drive: drive)
    let directories = try ancestorPaths(item.parent.path, drive: drive)
    guard let parent = directories.last else { throw CloudError.invalidResponse }
    let fileURL = parent.appendingPathComponent(item.name, isDirectory: false)
    try validateLocation(fileURL)
    try validateAdvertisedURL(item.webDavUrl, fileURL: fileURL, remoteID: remoteID)
    try validateAdvertisedURL(
      discoveryURL.map { String(decoding: $0, as: UTF8.self) }, fileURL: fileURL, remoteID: remoteID
    )

    let ancestors = try await verifyAncestors(
      directories, drive: drive, parentID: item.parent.id, authorization: authorization,
      requireCurrent: requireCurrent)
    let entry = try await subject(
      fileURL, authorization: authorization, requireCurrent: requireCurrent)
    let mimeType = item.file.mimeType.split(separator: ";", maxSplits: 1).first?
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard entry.location.id == Data(remoteID.utf8),
      !ancestors.contains(where: { $0.id == entry.location.id }),
      let version = ReceivedShareFileVersion(entry), version.length == item.size,
      version.etag.utf8.elementsEqual(item.etag.utf8), version.mediaType == mimeType
    else { throw ReceivedShareTransferError.changed }
    return Result(version: version, ancestors: ancestors)
  }

  private func decode(_ body: Data, remoteID: String, drive: Drive) throws -> Item {
    let item: Item
    do {
      item = try JSONDecoder().decode(Item.self, from: body)
    } catch { throw CloudError.invalidResponse }
    guard item.id.utf8.elementsEqual(remoteID.utf8), item.folder == nil, item.deleted == nil,
      drive.matchesRoot(item.parent.driveId),
      drive.owns(item.parent.id) || drive.matchesRoot(item.parent.id), item.size >= 0
    else { throw ReceivedShareTransferError.changed }
    guard item.size <= Int64(OrdinaryFileCopyReader.maximumBytes) else {
      throw CloudError.responseTooLarge
    }
    guard
      item.actions?.contains(where: {
        $0.utf8.elementsEqual("libre.graph/driveItem/content/read".utf8)
      }) == true
    else { throw ReceivedShareTransferError.permissionDenied }
    try OrdinaryFileCopyReader.validateName(item.name)
    _ = try OpenCloudClient.strongETag(item.etag)
    return item
  }

  private func ancestorPaths(_ path: String, drive: Drive) throws -> [URL] {
    guard path.utf8.count <= ReceivedShareDAV.maximumLocationBytes else {
      throw CloudError.invalidEndpoint
    }
    let root = policy.server.appendingPathComponent("dav/spaces").appendingPathComponent(drive.base)
    if path == "." || path == "/" { return [root] }
    let withoutSlash = path.hasPrefix("/") ? path.dropFirst() : path[...]
    let names = withoutSlash.split(separator: "/", omittingEmptySubsequences: false)
    guard (1...ReceivedSharesClient.maximumDescendantDepth).contains(names.count)
    else { throw CloudError.invalidEndpoint }
    var ancestors = [root]
    var current = root
    for name in names {
      try OrdinaryFileCopyReader.validateName(String(name))
      current.appendPathComponent(String(name), isDirectory: false)
      try validateLocation(current)
      ancestors.append(current)
    }
    return ancestors
  }

  private func verifyAncestors(
    _ paths: [URL], drive: Drive, parentID: String, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> [ReceivedShareDAV.Location] {
    var locations: [ReceivedShareDAV.Location] = []
    var seen = Set<Data>()
    for path in paths {
      let entry: ReceivedShareDAV.Entry
      do {
        entry = try await subject(
          path, authorization: authorization, requireCurrent: requireCurrent)
      } catch CloudError.http(403) {
        throw ReceivedShareTransferError.ancestorUnverified
      } catch CloudError.http(404) {
        throw ReceivedShareTransferError.ancestorUnverified
      }
      let id = String(decoding: entry.location.id, as: UTF8.self)
      guard entry.isFolder, seen.insert(entry.location.id).inserted,
        locations.isEmpty ? drive.matchesRoot(id) : drive.owns(id)
      else { throw ReceivedShareTransferError.changed }
      locations.append(entry.location)
    }
    guard
      locations.last?.id == Data(parentID.utf8)
        || (locations.count == 1 && drive.matchesRoot(parentID))
    else {
      throw ReceivedShareTransferError.changed
    }
    return locations
  }

  private func subject(
    _ url: URL, authorization: String, requireCurrent: @Sendable () async throws -> Void
  ) async throws -> ReceivedShareDAV.Entry {
    let metadata = try await graph.readCurrent(
      url, authorization: authorization, depth: "0", maximumBytes: 1_024 * 1_024,
      requireCurrent: requireCurrent)
    return try ReceivedShareDAV.subject(metadata.body, at: url, policy: policy)
  }

  private func validateAdvertisedURL(_ raw: String?, fileURL: URL, remoteID: String) throws {
    guard let raw else { return }
    guard let url = URL(string: raw), url.absoluteString.utf8.elementsEqual(raw.utf8) else {
      throw CloudError.invalidEndpoint
    }
    try validateLocation(url)
    let alias = policy.server.appendingPathComponent("dav/spaces").appendingPathComponent(remoteID)
    guard ReceivedShareDAV.samePath(url, fileURL) || ReceivedShareDAV.samePath(url, alias)
    else { throw CloudError.invalidEndpoint }
  }

  private func validateLocation(_ url: URL) throws {
    guard url.absoluteString.utf8.count <= ReceivedShareDAV.maximumLocationBytes else {
      throw CloudError.invalidEndpoint
    }
    try policy.sameOrigin(url)
    try policy.refuseVault(url)
  }

  private struct Drive {
    let base: String
    let root: String

    init(driveID: String, itemID: String) throws {
      guard ReceivedShareTextExpectation.isFullFileID(Data(itemID.utf8)),
        let opaque = itemID.firstIndex(of: "!"), let divider = itemID.firstIndex(of: "$")
      else { throw ReceivedShareTransferError.changed }
      base = String(itemID[..<opaque])
      root = base + "!" + itemID[itemID.index(after: divider)..<opaque]
      guard matchesRoot(driveID) else { throw ReceivedShareTransferError.changed }
    }

    func matchesRoot(_ id: String) -> Bool {
      id.utf8.elementsEqual(base.utf8) || id.utf8.elementsEqual(root.utf8)
    }

    func owns(_ id: String) -> Bool {
      ReceivedShareTextExpectation.isFullFileID(Data(id.utf8))
        && id.utf8.starts(with: (base + "!").utf8)
    }
  }

  private struct Item: Decodable {
    struct File: Decodable { let mimeType: String }
    struct Parent: Decodable {
      let id: String
      let driveId: String
      let path: String
    }

    let id: String
    let name: String
    let size: Int64
    let etag: String
    let file: File
    let parent: Parent
    let folder: ReceivedSharesClient.Facet?
    let deleted: ReceivedSharesClient.Facet?
    let webDavUrl: String?
    let actions: [String]?

    enum CodingKeys: String, CodingKey {
      case id, name, size, file, folder, deleted, webDavUrl
      case etag = "eTag"
      case parent = "parentReference"
      case actions = "@libre.graph.permissions.actions.allowedValues"
    }
  }
}
