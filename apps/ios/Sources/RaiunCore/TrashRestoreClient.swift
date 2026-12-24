import Foundation
import Synchronization

public enum TrashRestoreError: Error, Equatable, Sendable, LocalizedError {
  case unverifiedFile, staleTarget, destinationOccupied, outcomeUncertain

  public var errorDescription: String? {
    switch self {
    case .unverifiedFile: "This deleted file cannot be verified for a safe restore."
    case .staleTarget:
      "The deleted file or its original folder changed. Refresh Deleted files before continuing."
    case .destinationOccupied:
      "The proposed name is already in use. Review a new restore name before continuing."
    case .outcomeUncertain:
      "The restore could not be confirmed. Refresh Deleted files and the original folder before trying again."
    }
  }
}

/// A one-use review of one name in an already existing ordinary folder.
public struct TrashUniqueRestoreOffer: Identifiable, Sendable {
  public let id: UUID
  public let entryID: String
  public let filename: String
  public let folder: URL
  fileprivate let server: URL
  fileprivate let entry: TrashEntry
  fileprivate let space: CloudSpace
  fileprivate let parentID: String
  fileprivate let before: TrashOrdinaryFile?
  fileprivate let use = Use()

  fileprivate final class Use: Sendable {
    private let used = Mutex(false)

    func claim() -> Bool {
      used.withLock { value in
        guard !value else { return false }
        value = true
        return true
      }
    }
  }
}

public struct TrashRestoreAcknowledgement: Sendable {
  public let accountID: String
  public let spaceID: String
  public let entryID: String
  public let item: CloudItem
}

/// A server-side move of one deleted file. Never reads the contents of the trash item.
public struct TrashRestoreClient: Sendable {
  private let account: CloudAccount
  private let metadataTransport: any HTTPTransport
  private let actionTransport: any TrashRestoreActionTransport
  private static let ordinaryExtensions: Set<String> = [
    "7z", "aac", "avi", "bmp", "csv", "doc", "docx", "epub", "flac", "gif", "heic", "heif",
    "jpeg", "jpg", "m4a", "md", "mkv", "mov", "mp3", "mp4", "odg", "odp", "ods", "odt",
    "ogg", "pdf", "png", "ppt", "pptx", "rtf", "svg", "tar", "tif", "tiff", "tsv", "txt",
    "wav", "webm", "webp", "xls", "xlsx", "zip",
  ]

  public init(
    account: CloudAccount, metadataTransport: any HTTPTransport = URLSessionTransport(),
    actionTransport: any TrashRestoreActionTransport = URLSessionTrashRestoreTransport()
  ) {
    self.account = account
    self.metadataTransport = metadataTransport
    self.actionTransport = actionTransport
  }

  /// Local eligibility only. The server must still confirm the exact item and folder.
  public static func canOffer(_ entry: TrashEntry) -> Bool {
    (try? originalComponents(entry)) != nil
  }

  public func prepareUniqueName(
    _ entry: TrashEntry, from captured: TrashListing, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> TrashUniqueRestoreOffer {
    guard captured.accountID.utf8.elementsEqual(account.id.utf8)
    else { throw TrashRestoreError.staleTarget }
    let route = try routes(entry, space: captured.space)
    guard Self.hasFreshFile(entry, in: captured) else { throw TrashRestoreError.staleTarget }
    let nonce = UUID()
    let filename = try Self.uniqueName(entry.name, nonce: nonce)
    let destination = try route.policy.child(
      name: filename, parent: route.folder, root: captured.space.davRoot)
    let transport = scopedMetadata(requireCurrent)
    let fresh = try await TrashClient(account: account, transport: transport)
      .inventory(in: captured.space, credential: credential)
    guard Self.hasFreshFile(entry, in: fresh) else {
      throw TrashRestoreError.staleTarget
    }
    let checked = try await checkParent(
      route, destination: destination, space: captured.space, credential: credential,
      transport: transport, requireCurrent: requireCurrent)
    guard checked.result == nil else { throw TrashRestoreError.destinationOccupied }
    return TrashUniqueRestoreOffer(
      id: nonce, entryID: entry.id, filename: filename, folder: route.folder,
      server: account.server,
      entry: entry, space: captured.space, parentID: checked.id,
      before: try checked.original.map(TrashOrdinaryFile.init))
  }

  public func restore(
    _ offer: TrashUniqueRestoreOffer, credential: AccessCredential,
    beforeMove: @escaping @Sendable () async throws -> Void = {},
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> TrashRestoreAcknowledgement {
    guard offer.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      offer.use.claim()
    else { throw TrashRestoreError.staleTarget }
    let route = try routes(offer.entry, space: offer.space)
    let destination = try route.policy.child(
      name: offer.filename, parent: route.folder, root: offer.space.davRoot)
    let transport = scopedMetadata(requireCurrent)
    try await checkBeforeMove(
      offer, route: route, destination: destination, credential: credential,
      transport: transport, requireCurrent: requireCurrent)

    var request = URLRequest(url: route.source)
    request.httpMethod = "MOVE"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue(destination.absoluteString, forHTTPHeaderField: "Destination")
    request.setValue("F", forHTTPHeaderField: "Overwrite")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    try await requireCurrent()
    try Task.checkCancellation()
    try await beforeMove()
    try await requireCurrent()
    try Task.checkCancellation()
    do {
      let response = try await actionTransport.move(request)
      let updated = try await checkAfterMove(
        offer, response: response, route: route, destination: destination,
        credential: credential, transport: transport, requireCurrent: requireCurrent)
      return TrashRestoreAcknowledgement(
        accountID: account.id, spaceID: offer.space.id, entryID: offer.entryID, item: updated)
    } catch {
      // Dispatch may have succeeded. Never repeat MOVE or report a partial postcondition.
      throw TrashRestoreError.outcomeUncertain
    }
  }

  private func scopedMetadata(_ requireCurrent: @escaping @Sendable () async throws -> Void)
    -> ScopedReadTransport
  {
    ScopedReadTransport(
      base: metadataTransport, requireCurrent: requireCurrent, requireExactResponseURL: true)
  }
}

extension TrashRestoreClient {
  private struct Routes {
    let policy: EndpointPolicy
    let source: URL
    let original: URL
    let folder: URL
  }

  private struct Parent {
    let id: String
    let original: CloudItem?
    let result: CloudItem?
  }

  private static func originalComponents(_ entry: TrashEntry) throws -> [String] {
    guard entry.restoreFileEvidence, !entry.isFolder, entry.encryption != .encrypted,
      entry.size.map({ $0 >= 0 }) == true, entry.deletedAt != nil,
      !entry.id.isEmpty, !entry.id.lowercased().hasSuffix(".vault"),
      !entry.id.contains(where: { "*?[]%".contains($0) }),
      let path = entry.originalPath, path.hasPrefix("/"), !path.hasSuffix("/"),
      ordinaryExtensions.contains((entry.name as NSString).pathExtension.lowercased())
    else { throw TrashRestoreError.unverifiedFile }
    let components = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
      .map(String.init)
    guard (1...32).contains(components.count),
      components.last?.utf8.elementsEqual(entry.name.utf8) == true
    else { throw TrashRestoreError.unverifiedFile }
    for component in components {
      for spelling in [component, FolderSyncReview.foldedName(component)] {
        guard spelling.utf8.count <= 255, !spelling.hasPrefix("."),
          spelling == spelling.trimmingCharacters(in: .whitespacesAndNewlines),
          !spelling.contains(where: { "*?[]%".contains($0) }),
          !spelling.unicodeScalars.contains(where: { $0.properties.generalCategory == .format })
        else { throw TrashRestoreError.unverifiedFile }
        do { try EndpointPolicy.validateName(spelling) } catch {
          throw TrashRestoreError.unverifiedFile
        }
      }
    }
    return components
  }

  private static func hasFreshFile(_ entry: TrashEntry, in listing: TrashListing) -> Bool {
    TrashPurgeClient.containsExactEntry(entry, in: listing)
      && listing.entries.contains { $0.id.utf8.elementsEqual(entry.id.utf8) && canOffer($0) }
  }

  private static func uniqueName(_ original: String, nonce: UUID) throws -> String {
    let extensionName = "." + (original as NSString).pathExtension
    let suffix = "-" + nonce.uuidString.lowercased() + extensionName
    var stem = original.dropLast(extensionName.count)
    while !stem.isEmpty && stem.utf8.count + suffix.utf8.count > 255 {
      stem = stem.dropLast()
    }
    guard !stem.isEmpty else { throw TrashRestoreError.unverifiedFile }
    let name = String(stem) + suffix
    try EndpointPolicy.validateName(name)
    return name
  }

  private func routes(_ entry: TrashEntry, space: CloudSpace) throws -> Routes {
    guard entry.accountID.utf8.elementsEqual(account.id.utf8),
      entry.spaceID.utf8.elementsEqual(space.id.utf8)
    else { throw TrashRestoreError.staleTarget }
    let endpoint = try TrashEndpoint(account: account, space: space)
    let source = try TrashPurgeClient.target(entry.id, endpoint: endpoint)
    let components = try Self.originalComponents(entry)
    let policy = try EndpointPolicy(server: account.server)
    var folder = space.davRoot
    for name in components.dropLast() {
      folder = try policy.child(name: name, parent: folder, root: space.davRoot)
    }
    let original = try policy.child(name: entry.name, parent: folder, root: space.davRoot)
    return Routes(policy: policy, source: source, original: original, folder: folder)
  }

  private func checkParent(
    _ route: Routes, destination: URL, space: CloudSpace, credential: AccessCredential,
    transport: ScopedReadTransport, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> Parent {
    let client = OpenCloudClient(account: account, transport: transport)
    guard
      let parent = try await client.automaticBackupParent(
        destination: route.original, under: space.davRoot, expectedBaseID: space.rootItemID,
        in: space, credential: credential, requireCurrent: requireCurrent)
    else { throw TrashRestoreError.staleTarget }
    let items = try await client.listing(
      route.folder, space: space, children: true, expectedID: parent.id, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true)
    guard items.count <= 10_000 else { throw CloudError.responseTooLarge }
    let original = try Self.match(route.original, items: items)
    let fromAncestry: TrashOrdinaryFile?
    switch parent.original {
    case .missing: fromAncestry = nil
    case .occupied(let item): fromAncestry = try TrashOrdinaryFile(item)
    }
    guard try original.map(TrashOrdinaryFile.init) == fromAncestry else {
      throw TrashRestoreError.staleTarget
    }
    return Parent(
      id: parent.id, original: original, result: try Self.match(destination, items: items))
  }

  private static func match(_ target: URL, items: [CloudItem]) throws -> CloudItem? {
    let name = target.lastPathComponent
    let folded = FolderSyncReview.foldedName(name)
    let matches = items.filter { FolderSyncReview.foldedName($0.name) == folded }
    guard let item = matches.first else { return nil }
    guard matches.count == 1, item.name.utf8.elementsEqual(name.utf8),
      item.url.absoluteString.utf8.elementsEqual(target.absoluteString.utf8),
      items.filter({ $0.id.utf8.elementsEqual(item.id.utf8) }).count == 1
    else { throw TrashRestoreError.staleTarget }
    return item
  }

  private func checkBeforeMove(
    _ offer: TrashUniqueRestoreOffer, route: Routes, destination: URL,
    credential: AccessCredential, transport: ScopedReadTransport,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    let checked = try await checkParent(
      route, destination: destination, space: offer.space, credential: credential,
      transport: transport, requireCurrent: requireCurrent)
    guard checked.id.utf8.elementsEqual(offer.parentID.utf8),
      try checked.original.map(TrashOrdinaryFile.init) == offer.before
    else { throw TrashRestoreError.staleTarget }
    guard checked.result == nil else { throw TrashRestoreError.destinationOccupied }
    let fresh = try await TrashClient(account: account, transport: transport)
      .inventory(in: offer.space, credential: credential)
    guard Self.hasFreshFile(offer.entry, in: fresh) else {
      throw TrashRestoreError.staleTarget
    }
  }

  private func checkAfterMove(
    _ offer: TrashUniqueRestoreOffer, response: TrashRestoreMoveResponse, route: Routes,
    destination: URL, credential: AccessCredential, transport: ScopedReadTransport,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> CloudItem {
    try await requireCurrent()
    guard response.status == 201, response.isEmpty,
      response.url.absoluteString.utf8.elementsEqual(route.source.absoluteString.utf8),
      let fileID = response.fileID, !fileID.isEmpty, fileID.utf8.count <= 4_096
    else { throw TrashRestoreError.outcomeUncertain }
    let etag = try OpenCloudClient.strongETag(response.etag)
    let checked = try await checkParent(
      route, destination: destination, space: offer.space, credential: credential,
      transport: transport, requireCurrent: requireCurrent)
    guard checked.id.utf8.elementsEqual(offer.parentID.utf8),
      try checked.original.map(TrashOrdinaryFile.init) == offer.before,
      let result = checked.result, result.id.utf8.elementsEqual(fileID.utf8),
      result.size == offer.entry.size, result.etag?.utf8.elementsEqual(etag.utf8) == true
    else { throw TrashRestoreError.outcomeUncertain }
    let expected = try TrashOrdinaryFile(result)
    let read = try await OpenCloudClient(account: account, transport: transport).listing(
      destination, space: offer.space, children: false, expectedID: fileID, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true)
    guard read.count == 1, let actual = read.first, try TrashOrdinaryFile(actual) == expected else {
      throw TrashRestoreError.outcomeUncertain
    }
    let trash = try await TrashClient(account: account, transport: transport)
      .inventory(in: offer.space, credential: credential)
    guard !trash.entries.contains(where: { $0.id.utf8.elementsEqual(offer.entryID.utf8) })
    else { throw TrashRestoreError.outcomeUncertain }
    try await requireCurrent()
    try Task.checkCancellation()
    return actual
  }
}

private struct TrashOrdinaryFile: Equatable, Sendable {
  let id: Data
  let name: Data
  let url: Data
  let etag: Data
  let size: Int64

  init(_ item: CloudItem) throws {
    guard !item.isFolder, !item.isEncryptedBoundary, !item.id.isEmpty,
      let size = item.size, size >= 0
    else { throw TrashRestoreError.unverifiedFile }
    id = Data(item.id.utf8)
    name = Data(item.name.utf8)
    url = Data(item.url.absoluteString.utf8)
    etag = Data(try OpenCloudClient.strongETag(item.etag).utf8)
    self.size = size
  }
}
