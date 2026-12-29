import Foundation
import Synchronization

/// A display row. Its private selection identity must be revalidated before opening.
public struct ReceivedShare: Identifiable, Sendable {
  public let id: Data
  public let name: String
  public let isFolder: Bool
  public let isHidden: Bool
  fileprivate let selection: Selection
  fileprivate let visibilityDrive: String?

  public var canChangeVisibility: Bool {
    isFolder && !selection.isDeleted && visibilityDrive != nil
      && selection.driveID?.isEmpty == false && id != selection.remoteID
      && !name.lowercased().hasSuffix(".vault")
  }

  public var canPrepareDirectFile: Bool {
    !isFolder && !isHidden && !selection.isDeleted && selection.driveID?.isEmpty == false
      && id != selection.remoteID && ReceivedShareTextExpectation.isFullFileID(selection.remoteID)
      && !name.lowercased().hasSuffix(".vault")
  }

  fileprivate struct Selection: Equatable, Sendable {
    let accountID: Data
    let server: Data
    let remoteID: Data
    let driveID: Data?
    let advertisedURL: Data?
    let isDeleted: Bool
  }
}

extension ReceivedSharesClient {
  public func prepareDirectFile(
    _ selected: ReceivedShare, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> ReceivedShareTransferFile {
    let proof = try await proveDirectFile(
      selected, credential: credential, requireCurrent: requireCurrent)
    try await requireCurrent()
    try Task.checkCancellation()
    return ReceivedShareTransferFile(
      shareID: selected.id, selection: selected.selection, scope: .direct(proof.ancestors),
      version: proof.version)
  }

  public func readFileCopy(
    _ file: ReceivedShareTransferFile, in selected: ReceivedShare, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> Data {
    guard file.shareID == selected.id, file.selection == selected.selection
    else { throw ReceivedShareTransferError.changed }
    let authorization = try credential.header()
    try await requireCurrentFile(
      file, in: selected, credential: credential, requireCurrent: requireCurrent)
    let bytes = try await file.version.read(
      transport: downloadTransport, authorization: authorization,
      disallowsCellular: disallowsCellular,
      requireCurrent: requireCurrent)
    try await requireCurrentFile(
      file, in: selected, credential: credential, requireCurrent: requireCurrent)
    return bytes
  }

  private func requireCurrentFile(
    _ file: ReceivedShareTransferFile, in selected: ReceivedShare, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws {
    switch file.scope {
    case .direct(let ancestors):
      let current = try await proveDirectFile(
        selected, credential: credential, requireCurrent: requireCurrent)
      guard file.version.matches(current.version), ancestors.count == current.ancestors.count,
        zip(ancestors, current.ancestors).allSatisfy({ $0.0.matches($0.1) })
      else { throw ReceivedShareTransferError.changed }
    case .folder(let trail):
      try await requireCurrentFolderFile(
        file.version, in: selected, trail: trail, credential: credential,
        requireCurrent: requireCurrent)
    }
  }

  private func requireCurrentFolderFile(
    _ version: ReceivedShareFileVersion, in selected: ReceivedShare,
    trail: [ReceivedShareDAV.Location], credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws {
    guard let parent = trail.last, ReceivedShareDAV.isChild(version.location.url, of: parent.url)
    else { throw ReceivedShareTransferError.changed }
    let current = try await proveFolder(
      selected, trail: trail, verifyEveryParent: true, credential: credential,
      requireCurrent: requireCurrent)
    guard current.entries.contains(where: version.matches),
      !current.trail.contains(where: { $0.id == version.location.id })
    else { throw ReceivedShareTransferError.changed }
    try await current.proof.requireFileRead(
      version.location, driveID: current.driveID, authorization: credential.header(),
      requireCurrent: requireCurrent)
  }

  private func proveDirectFile(
    _ selected: ReceivedShare, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> ReceivedShareDirectFileProof.Result {
    guard selected.canPrepareDirectFile,
      selected.selection.accountID == Data(account.id.utf8),
      selected.selection.server == Data(account.server.absoluteString.utf8)
    else { throw ReceivedShareTransferError.changed }
    let active = try await list(credential: credential, requireCurrent: requireCurrent)
      .first { $0.id == selected.id }
    guard let active, active.canPrepareDirectFile, active.selection == selected.selection,
      let driveID = active.selection.driveID
    else { throw CloudError.http(404) }
    let policy = try EndpointPolicy(server: account.server)
    let proof = ReceivedShareDirectFileProof(
      graph: ReceivedShareFolderProof(client: self, policy: policy), policy: policy)
    return try await proof.resolve(
      driveID: String(decoding: driveID, as: UTF8.self),
      remoteID: String(decoding: active.selection.remoteID, as: UTF8.self),
      discoveryURL: active.selection.advertisedURL, authorization: credential.header(),
      requireCurrent: requireCurrent)
  }

  public static func uploadCopyName(from filename: String, nonce: UUID) throws -> String {
    try OrdinaryFileCopyReader.validateName(filename)
    let original = filename as NSString
    let stem = original.deletingPathExtension
    guard !stem.hasPrefix("."), !stem.isEmpty,
      !filename.unicodeScalars.contains(where: { $0.properties.generalCategory == .format })
    else { throw CloudError.invalidName }
    let suffix = original.pathExtension
    let name = stem + "-" + nonce.uuidString.lowercased() + (suffix.isEmpty ? "" : "." + suffix)
    try OrdinaryFileCopyReader.validateName(name)
    return name
  }

  /// Use a fresh, undisclosed random name because a conditional PUT alone does not
  /// establish atomic original-name creation across OpenCloud deployments.
  public func uploadCopy(
    from source: URL, filename: String, nonce: UUID, length: Int64,
    to folder: ReceivedShareUploadFolder, in selected: ReceivedShare, credential: AccessCredential,
    verifySource: @escaping @Sendable () async throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    guard folder.shareID == selected.id, folder.selection == selected.selection, length >= 0,
      let parent = folder.trail.last
    else { throw ReceivedShareTransferError.changed }
    let name = try Self.uploadCopyName(from: filename, nonce: nonce)
    let target = parent.url.appendingPathComponent(name, isDirectory: false)
    let policy = try EndpointPolicy(server: account.server)
    try policy.sameOrigin(target)
    try policy.refuseVault(target)
    guard ReceivedShareDAV.isChild(target, of: parent.url) else { throw CloudError.invalidEndpoint }
    let proveWritable: @Sendable () async throws -> ProvedFolder = {
      let current = try await proveFolder(
        selected, trail: folder.trail, verifyEveryParent: true, credential: credential,
        requireCurrent: requireCurrent)
      guard try await current.allowsUpload(credential: credential, requireCurrent: requireCurrent)
      else { throw CloudError.http(403) }
      return current
    }
    var request = URLRequest(
      url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.httpMethod = "PUT"
    request.httpShouldHandleCookies = false
    if disallowsCellular { request.allowsCellularAccess = false }
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("*", forHTTPHeaderField: "If-None-Match")
    request.setValue(String(length), forHTTPHeaderField: "Content-Length")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let writer = try uploadWriter(requireCurrent: requireCurrent)
    let submitted = Mutex(false)
    let receipt: FileUploadResponse
    do {
      try requireFreeName(name, in: await proveWritable())
      receipt = try await writer.upload(
        request: request, source: source, willSubmit: { submitted.withLock { $0 = true } },
        beforeUpload: {
          try self.requireFreeName(name, in: await proveWritable())
          try await verifySource()
          try await requireCurrent()
        })
    } catch CloudError.http(403) {
      throw ReceivedShareTransferError.permissionDenied
    } catch {
      if submitted.withLock({ $0 }) {
        throw ReceivedShareTransferError.uploadUncertain
      }
      throw error
    }
    do {
      try await confirmUpload(
        receipt, target: target, length: length, folder: folder, selected: selected,
        credential: credential, requireCurrent: requireCurrent)
    } catch {
      throw ReceivedShareTransferError.uploadUncertain
    }
  }

  private func requireFreeName(_ name: String, in folder: ProvedFolder) throws {
    guard !folder.entries.contains(where: { $0.name.utf8.elementsEqual(name.utf8) })
    else { throw FileUploadError.destinationOccupied }
  }

  private func uploadWriter(
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) throws -> FileUploader {
    let writer: any FileUploadTransport
    if let adapter = transport as? any FileUploadTransport {
      writer = adapter
    } else if let native = transport as? URLSessionTransport, native.allowsNativeFileTransfers {
      writer = URLSessionFileUploadTransport(singleUseAdmission: requireCurrent)
    } else {
      throw FileUploadError.invalidRequest
    }
    return FileUploader(
      transport: writer,
      preflight: ScopedReadTransport(
        base: transport, requireCurrent: requireCurrent,
        requireExactResponseURL: true))
  }

  private func confirmUpload(
    _ receipt: FileUploadResponse, target: URL, length: Int64,
    folder: ReceivedShareUploadFolder, selected: ReceivedShare, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws {
    guard receipt.status == 201, receipt.contentRange == nil,
      receipt.url.absoluteString.utf8.elementsEqual(target.absoluteString.utf8),
      let tag = try? OpenCloudClient.strongETag(receipt.etag)
    else { throw ReceivedShareTransferError.uploadUncertain }
    let verified = try await proveFolder(
      selected, trail: folder.trail, verifyEveryParent: true, credential: credential,
      requireCurrent: requireCurrent)
    guard
      verified.entries.contains(where: {
        !$0.isFolder && ReceivedShareDAV.samePath($0.location.url, target) && $0.size == length
          && $0.etag?.utf8.elementsEqual(tag.utf8) == true
      })
    else { throw ReceivedShareTransferError.uploadUncertain }
    try await requireCurrent()
    try Task.checkCancellation()
  }
}

public enum ReceivedShareVisibilityError: Error, Equatable, Sendable {
  case unavailable, changed, outcomeUncertain
}

public struct ReceivedShareFolderEntry: Identifiable, Sendable {
  public let id: Data
  public let name: String
  public let isFolder: Bool
  public let size: Int64?
}

public struct ReceivedShareNavigableEntry: Identifiable, Sendable {
  public let entry: ReceivedShareFolderEntry
  public let descendant: ReceivedShareDescendant?
  public let textPreview: ReceivedShareTextFile?
  public let imagePreview: ReceivedShareImageFile?
  public let transferableFile: ReceivedShareTransferFile?
  public var id: Data { entry.id }
}

/// An in-memory handle issued by a verified listing. Callers cannot supply paths or identifiers.
public struct ReceivedShareDescendant: Sendable {
  fileprivate let shareID: Data
  fileprivate let selection: ReceivedShare.Selection
  fileprivate let trail: [ReceivedShareDAV.Location]

  fileprivate func belongs(to share: ReceivedShare) -> Bool {
    shareID == share.id && selection == share.selection
  }
}

/// Identifies one ordinary text file from a proved received folder. It carries no grant token.
public struct ReceivedShareTextFile: Sendable {
  fileprivate let shareID: Data
  fileprivate let selection: ReceivedShare.Selection
  fileprivate let parentTrail: [ReceivedShareDAV.Location]
  fileprivate let location: ReceivedShareDAV.Location
}

/// Identifies one ordinary JPEG or PNG from a proved received folder. It carries no grant token.
public struct ReceivedShareImageFile: Sendable {
  fileprivate let shareID: Data
  fileprivate let selection: ReceivedShare.Selection
  fileprivate let parentTrail: [ReceivedShareDAV.Location]
  fileprivate let location: ReceivedShareDAV.Location
}

public struct ReceivedShareTransferFile: Sendable {
  fileprivate enum Scope: Sendable {
    case folder([ReceivedShareDAV.Location])
    case direct([ReceivedShareDAV.Location])
  }

  fileprivate let shareID: Data
  fileprivate let selection: ReceivedShare.Selection
  fileprivate let scope: Scope
  fileprivate let version: ReceivedShareFileVersion

  public var name: String { version.name }
  public var size: Int64 { version.length }
  public var canOpenText: Bool { version.isText }
  public var canOpenImage: Bool { version.isImage }
  public var canOpenPDF: Bool { version.isPDF }

  public func decodeTextPreview(_ verifiedBytes: Data) throws -> String {
    guard canOpenText, verifiedBytes.count == size,
      let text = String(validating: verifiedBytes, as: UTF8.self)
    else { throw FileDownloadError.invalidResponse }
    do { try TextEditorDocument.validateText(text) } catch {
      throw FileDownloadError.invalidResponse
    }
    return text
  }
}

public struct ReceivedShareFolderListing: Sendable {
  public let rows: [ReceivedShareNavigableEntry]
  public let uploadFolder: ReceivedShareUploadFolder?
}

/// A writable folder selection carries its original grant and path, not authority to write.
public struct ReceivedShareUploadFolder: Sendable {
  fileprivate let shareID: Data
  fileprivate let selection: ReceivedShare.Selection
  fileprivate let trail: [ReceivedShareDAV.Location]
}

/// Reads received share metadata and the immediate contents of a freshly proved folder.
public struct ReceivedSharesClient: Sendable {
  // DEV-LIMIT(IOS-021): The foreground inventory has a fixed transport and row budget.
  private static let maximumPageBytes = 4 * 1_024 * 1_024
  private static let maximumInventoryBytes = 16 * 1_024 * 1_024
  private static let maximumPages = 32
  private static let maximumItems = 10_000
  private static let shareJailDrive =
    "a0ca6a90-a365-4782-871e-d44447bbc668$a0ca6a90-a365-4782-871e-d44447bbc668"
  private static let maximumVisibilityResponseBytes = 1_024 * 1_024

  private let account: CloudAccount
  private let transport: any HTTPTransport
  private let downloadTransport: any FileDownloadTransport
  private let disallowsCellular: Bool

  public init(
    account: CloudAccount, transport: any HTTPTransport = URLSessionTransport(),
    downloadTransport: any FileDownloadTransport = URLSessionFileDownloadTransport(),
    disallowsCellular: Bool = false
  ) {
    self.account = account
    self.transport = transport
    self.downloadTransport = downloadTransport
    self.disallowsCellular = disallowsCellular
  }

  public func list(
    credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void = {}
  ) async throws -> [ReceivedShare] {
    try Task.checkCancellation()
    guard !account.id.isEmpty else { throw CloudError.invalidEndpoint }
    let policy = try EndpointPolicy(server: account.server)
    let endpoint = account.server.appendingPathComponent("graph/v1beta1/me/drive/sharedWithMe")
    let path = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)?.percentEncodedPath
    let authorization = try credential.header()
    var remaining = Self.maximumInventoryBytes
    var visited = Set<Data>()
    var identifiers = Set<Data>()
    var inventory: [ReceivedShare] = []
    var next: URL? = endpoint
    while let url = next {
      try Task.checkCancellation()
      try policy.sameOrigin(url, allowQuery: true)
      guard let path,
        let pagePath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
        pagePath.utf8.elementsEqual(path.utf8),
        visited.insert(Data(url.absoluteString.utf8)).inserted
      else { throw CloudError.invalidResponse }
      guard visited.count <= Self.maximumPages, remaining > 0 else {
        throw CloudError.responseTooLarge
      }
      try await requireCurrent()
      try Task.checkCancellation()
      let limit = min(remaining, Self.maximumPageBytes)
      let response = try await read(url, authorization: authorization, maximumBytes: limit)
      remaining -= response.body.count
      let page: Page
      do {
        page = try JSONDecoder().decode(Page.self, from: response.body)
      } catch {
        throw CloudError.invalidResponse
      }
      guard page.value.count <= Self.maximumItems - inventory.count else {
        throw CloudError.responseTooLarge
      }
      for item in page.value {
        try Task.checkCancellation()
        let row = try item.displayRow(account: account, policy: policy)
        guard identifiers.insert(row.id).inserted else { throw CloudError.invalidResponse }
        inventory.append(row)
      }
      next = try Self.nextPage(page.nextLink, relativeTo: url)
    }
    try await requireCurrent()
    try Task.checkCancellation()
    return inventory
  }

  func read(
    _ url: URL, authorization: String, depth: String? = nil, maximumBytes: Int
  ) async throws -> HTTPResponse {
    var request = URLRequest(url: url)
    request.httpMethod = depth == nil ? "GET" : "PROPFIND"
    if let depth {
      request.setValue(depth, forHTTPHeaderField: "Depth")
      request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
      request.httpBody = Data(ReceivedShareDAV.properties.utf8)
    }
    request.httpShouldHandleCookies = false
    if disallowsCellular { request.allowsCellularAccess = false }
    request.setValue(authorization, forHTTPHeaderField: "Authorization")
    request.setValue(
      depth == nil ? "application/json" : "application/xml", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let response = try await transport.send(request, maximumResponseBytes: maximumBytes)
    try Task.checkCancellation()
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.status == (depth == nil ? 200 : 207) else {
      throw CloudError.http(response.status)
    }
    guard response.contentRange == nil,
      response.url?.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) == true
    else { throw CloudError.invalidResponse }
    return response
  }

  static func nextPage(_ reference: String?, relativeTo url: URL) throws -> URL? {
    guard let reference else { return nil }
    guard (1...16_384).contains(reference.utf8.count),
      reference.utf8.elementsEqual(reference.trimmingCharacters(in: .whitespacesAndNewlines).utf8),
      !reference.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      let result = URL(string: reference, relativeTo: url)?.absoluteURL
    else { throw CloudError.invalidResponse }
    return result
  }

  private struct Page: Decodable {
    let value: [WireItem]
    let nextLink: String?

    enum CodingKeys: String, CodingKey {
      case value
      case nextLink = "@odata.nextLink"
    }
  }

  struct Facet: Decodable {
    private enum CodingKeys: String, CodingKey { case childCount }

    init(from decoder: Decoder) throws {
      _ = try decoder.container(keyedBy: CodingKeys.self)
    }
  }

  struct Parent: Decodable {
    let driveId: String?
  }

  private struct MountParent: Decodable {
    let driveID: String?
    let driveType: String?

    private enum CodingKeys: String, CodingKey { case driveId, driveType }

    init(from decoder: Decoder) throws {
      // Invalid optional mutation metadata must not take the read-only browser offline.
      let fields = try? decoder.container(keyedBy: CodingKeys.self)
      driveID = try? fields?.decode(String.self, forKey: .driveId)
      driveType = try? fields?.decode(String.self, forKey: .driveType)
    }
  }

  private struct WireItem: Decodable {

    struct Remote: Decodable {
      let id: String
      let name: String?
      let folder: Facet?
      let file: Facet?
      let webDavUrl: URL?
      let parentReference: Parent?
      let deleted: Facet?
    }

    let id: String
    let name: String?
    let folder: Facet?
    let file: Facet?
    let remoteItem: Remote
    let parentReference: MountParent?
    let deleted: Facet?
    let hidden: Bool?

    enum CodingKeys: String, CodingKey {
      case id, name, folder, file, remoteItem, parentReference, deleted
      case hidden = "@UI.Hidden"
    }

    func displayRow(account: CloudAccount, policy: EndpointPolicy) throws -> ReceivedShare {
      let displayName =
        name.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        ?? remoteItem.name
      let isFolder = folder != nil || remoteItem.folder != nil
      let isFile = file != nil || remoteItem.file != nil
      guard let displayName, Self.validText(displayName), Self.validText(id),
        Self.validText(remoteItem.id), isFolder != isFile
      else { throw CloudError.invalidResponse }
      if let location = remoteItem.webDavUrl {
        try policy.sameOrigin(location)
      }
      return ReceivedShare(
        id: Data(id.utf8), name: displayName, isFolder: isFolder, isHidden: hidden == true,
        selection: ReceivedShare.Selection(
          accountID: Data(account.id.utf8), server: Data(account.server.absoluteString.utf8),
          remoteID: Data(remoteItem.id.utf8),
          driveID: remoteItem.parentReference?.driveId.map { Data($0.utf8) },
          advertisedURL: remoteItem.webDavUrl.map { Data($0.absoluteString.utf8) },
          isDeleted: deleted != nil || remoteItem.deleted != nil),
        visibilityDrive: visibilityDrive)
    }

    private var visibilityDrive: String? {
      let jail = ReceivedSharesClient.shareJailDrive
      let prefix = jail + "!"
      guard hidden != nil, parentReference?.driveType == "virtual",
        let drive = parentReference?.driveID, drive.utf8.elementsEqual(jail.utf8),
        id.utf8.starts(with: prefix.utf8)
      else { return nil }
      let suffix = id.utf8.dropFirst(prefix.utf8.count)
      // Reva's opaque share IDs may include colon-separated storage and Space IDs.
      guard !suffix.isEmpty, suffix.last != 58,
        suffix.allSatisfy({ byte in
          (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            || [45, 46, 58, 95].contains(byte)
        })
      else { return nil }
      return drive
    }

    private static func validText(_ value: String) -> Bool {
      (1...4_096).contains(value.utf8.count)
        && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
  }
}

extension ReceivedSharesClient {
  /// Updates only the recipient visibility of a verified ordinary folder aggregate.
  /// A result holds the fresh server inventory. After dispatch, failures require an explicit read.
  public func setHidden(
    _ hidden: Bool, for selected: ReceivedShare, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> [ReceivedShare] {
    try await requireCurrent()
    try Task.checkCancellation()
    guard selected.canChangeVisibility, selected.isHidden != hidden,
      selected.selection.accountID == Data(account.id.utf8),
      selected.selection.server == Data(account.server.absoluteString.utf8),
      let outerDrive = selected.visibilityDrive, let remoteDrive = selected.selection.driveID,
      Data(outerDrive.utf8) != remoteDrive
    else { throw ReceivedShareVisibilityError.unavailable }

    let current = try await list(credential: credential, requireCurrent: requireCurrent)
      .first { $0.id == selected.id }
    guard let current, sameVisibilityTarget(current, selected),
      current.name.utf8.elementsEqual(selected.name.utf8), current.isHidden == selected.isHidden
    else { throw ReceivedShareVisibilityError.changed }

    let policy = try EndpointPolicy(server: account.server)
    let authorization = try credential.header()
    let proof = ReceivedShareFolderProof(client: self, policy: policy)
    try await proof.requireOrdinaryRoot(
      driveID: String(decoding: remoteDrive, as: UTF8.self),
      remoteID: String(decoding: selected.selection.remoteID, as: UTF8.self),
      discoveryURL: selected.selection.advertisedURL, authorization: authorization,
      requireCurrent: requireCurrent)

    let endpoint = account.server.appendingPathComponent("graph/v1beta1/drives")
      .appendingPathComponent(outerDrive).appendingPathComponent("items")
      .appendingPathComponent(String(decoding: selected.id, as: UTF8.self))
    try policy.sameOrigin(endpoint)
    var request = URLRequest(url: endpoint)
    request.httpMethod = "PATCH"
    request.httpShouldHandleCookies = false
    request.setValue(authorization, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.httpBody = try JSONEncoder().encode(["@UI.Hidden": hidden])
    try await requireCurrent()
    try Task.checkCancellation()

    do {
      let response = try await transport.send(
        request, maximumResponseBytes: Self.maximumVisibilityResponseBytes)
      try await requireCurrent()
      try Task.checkCancellation()
      guard response.status == 200, response.contentRange == nil,
        response.url?.absoluteString.utf8.elementsEqual(endpoint.absoluteString.utf8) == true,
        response.body.count <= Self.maximumVisibilityResponseBytes
      else { throw ReceivedShareVisibilityError.outcomeUncertain }
      let wire = try JSONDecoder().decode(WireItem.self, from: response.body)
      let acknowledgement = try wire.displayRow(account: account, policy: policy)
      guard acknowledgement.canChangeVisibility, acknowledgement.id == selected.id,
        acknowledgement.visibilityDrive == outerDrive,
        acknowledgement.selection.remoteID == selected.selection.remoteID,
        acknowledgement.selection.driveID == remoteDrive, acknowledgement.isHidden == hidden
      else { throw ReceivedShareVisibilityError.outcomeUncertain }
      let refreshed = try await list(credential: credential, requireCurrent: requireCurrent)
      guard let confirmed = refreshed.first(where: { $0.id == selected.id }),
        sameVisibilityTarget(confirmed, selected), confirmed.isHidden == hidden
      else { throw ReceivedShareVisibilityError.outcomeUncertain }
      try await requireCurrent()
      try Task.checkCancellation()
      return refreshed
    } catch { throw ReceivedShareVisibilityError.outcomeUncertain }
  }

  private func sameVisibilityTarget(_ lhs: ReceivedShare, _ rhs: ReceivedShare) -> Bool {
    lhs.canChangeVisibility && lhs.id == rhs.id && lhs.visibilityDrive == rhs.visibilityDrive
      && lhs.selection == rhs.selection
  }
}

extension ReceivedSharesClient {
  // DEV-LIMIT(IOS-021): Bound the number of ancestor checks for one foreground navigation.
  static let maximumDescendantDepth = 8

  /// Opens only the selected share root.
  public func browseFolder(
    _ selected: ReceivedShare, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void = {}
  ) async throws -> [ReceivedShareFolderEntry] {
    let rows = try await browseNavigableFolder(
      selected, credential: credential, requireCurrent: requireCurrent)
    return rows.map(\.entry)
  }

  /// Opens the share root and returns handles for its verified ordinary child folders.
  public func browseNavigableFolder(
    _ selected: ReceivedShare, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> [ReceivedShareNavigableEntry] {
    try await browseNavigableFolder(
      selected, trail: [], credential: credential, requireCurrent: requireCurrent
    ).rows
  }

  /// Refreshes trust in the share, then opens an exact folder issued for the displayed parent.
  public func browseNavigableFolder(
    _ selected: ReceivedShare, parent: ReceivedShareDescendant?,
    opening child: ReceivedShareDescendant,
    credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void
  ) async throws -> [ReceivedShareNavigableEntry] {
    let trail = try childTrail(child, under: parent, for: selected)
    return try await browseNavigableFolder(
      selected, trail: trail, credential: credential, requireCurrent: requireCurrent
    ).rows
  }

  public func browseFolderActions(
    _ selected: ReceivedShare, parent: ReceivedShareDescendant?,
    opening child: ReceivedShareDescendant?, includeUpload: Bool = true,
    credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void = {}
  ) async throws -> ReceivedShareFolderListing {
    let trail = try child.map { try childTrail($0, under: parent, for: selected) } ?? []
    guard parent == nil || child != nil else { throw CloudError.http(404) }
    return try await browseNavigableFolder(
      selected, trail: trail, includeUpload: includeUpload, credential: credential,
      requireCurrent: requireCurrent)
  }

  private func childTrail(
    _ child: ReceivedShareDescendant, under parent: ReceivedShareDescendant?,
    for selected: ReceivedShare
  ) throws -> [ReceivedShareDAV.Location] {
    let maximumTrailLength = Self.maximumDescendantDepth + 1
    guard child.belongs(to: selected), (2...maximumTrailLength).contains(child.trail.count) else {
      throw CloudError.http(404)
    }
    if let parent {
      guard parent.belongs(to: selected), child.trail.count == parent.trail.count + 1,
        zip(parent.trail, child.trail).allSatisfy({ $0.0.matches($0.1) })
      else { throw CloudError.http(404) }
    } else if child.trail.count != 2 {
      throw CloudError.http(404)
    }
    return child.trail
  }

  private func browseNavigableFolder(
    _ selected: ReceivedShare, trail: [ReceivedShareDAV.Location], includeUpload: Bool = false,
    credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> ReceivedShareFolderListing {
    let listing = try await proveFolder(
      selected, trail: trail, verifyEveryParent: false, credential: credential,
      requireCurrent: requireCurrent)
    let current = listing.share
    let ancestorIDs = Set(listing.trail.map(\.id))
    let canDescend = listing.trail.count <= Self.maximumDescendantDepth
    let rows = listing.entries.map { entry in
      let child: ReceivedShareDescendant?
      if canDescend, entry.isFolder, !ancestorIDs.contains(entry.location.id),
        entry.location.url.absoluteString.utf8.count <= ReceivedShareDAV.maximumLocationBytes
      {
        child = ReceivedShareDescendant(
          shareID: current.id, selection: current.selection, trail: listing.trail + [entry.location]
        )
      } else {
        child = nil
      }
      return ReceivedShareNavigableEntry(
        entry: ReceivedShareFolderEntry(
          id: entry.location.id, name: entry.name, isFolder: entry.isFolder, size: entry.size),
        descendant: child,
        textPreview: ReceivedShareTextExpectation(entry) != nil
          && !ancestorIDs.contains(entry.location.id)
          ? ReceivedShareTextFile(
            shareID: current.id, selection: current.selection,
            parentTrail: listing.trail, location: entry.location)
          : nil,
        imagePreview: ReceivedShareImageExpectation(entry) != nil
          && !ancestorIDs.contains(entry.location.id)
          ? ReceivedShareImageFile(
            shareID: current.id, selection: current.selection,
            parentTrail: listing.trail, location: entry.location)
          : nil,
        transferableFile: !ancestorIDs.contains(entry.location.id)
          ? ReceivedShareFileVersion(entry).map {
            ReceivedShareTransferFile(
              shareID: current.id, selection: current.selection, scope: .folder(listing.trail),
              version: $0)
          }
          : nil)
    }
    let upload: ReceivedShareUploadFolder?
    if includeUpload, !current.isHidden,
      (try? await listing.allowsUpload(credential: credential, requireCurrent: requireCurrent))
        == true
    {
      upload = ReceivedShareUploadFolder(
        shareID: current.id, selection: current.selection, trail: listing.trail)
    } else {
      upload = nil
    }
    try await requireCurrent()
    try Task.checkCancellation()
    return ReceivedShareFolderListing(rows: rows, uploadFolder: upload)
  }

  /// Reads the current version of the same scoped file. It never writes a local file.
  public func previewText(
    _ file: ReceivedShareTextFile, in selected: ReceivedShare, parent: ReceivedShareDescendant?,
    credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void
  ) async throws -> String {
    guard file.shareID == selected.id, file.selection == selected.selection,
      let pinnedParent = file.parentTrail.last,
      ReceivedShareDAV.isChild(file.location.url, of: pinnedParent.url)
    else { throw CloudError.http(404) }
    if let parent {
      guard parent.belongs(to: selected), parent.trail.count == file.parentTrail.count,
        zip(parent.trail, file.parentTrail).allSatisfy({ $0.0.matches($0.1) })
      else { throw CloudError.http(404) }
    } else if file.parentTrail.count != 1 {
      throw CloudError.http(404)
    }
    let current = try await proveFolder(
      selected, trail: file.parentTrail, verifyEveryParent: true, credential: credential,
      requireCurrent: requireCurrent)
    guard let entry = current.entries.first(where: { $0.location.matches(file.location) }),
      !current.trail.contains(where: { $0.id == entry.location.id }),
      let expected = ReceivedShareTextExpectation(entry)
    else { throw CloudError.http(404) }
    let authorization = try credential.header()
    try await current.proof.requireFileRead(
      entry.location, driveID: current.driveID, authorization: authorization,
      requireCurrent: requireCurrent)
    return try await expected.read(
      transport: downloadTransport, authorization: authorization, requireCurrent: requireCurrent)
  }

  /// Reads one complete, freshly verified JPEG or PNG into bounded memory only.
  public func previewImage(
    _ file: ReceivedShareImageFile, in selected: ReceivedShare,
    parent: ReceivedShareDescendant?, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> Data {
    guard file.shareID == selected.id, file.selection == selected.selection,
      let pinnedParent = file.parentTrail.last,
      ReceivedShareDAV.isChild(file.location.url, of: pinnedParent.url)
    else { throw CloudError.http(404) }
    if let parent {
      guard parent.belongs(to: selected), parent.trail.count == file.parentTrail.count,
        zip(parent.trail, file.parentTrail).allSatisfy({ $0.0.matches($0.1) })
      else { throw CloudError.http(404) }
    } else if file.parentTrail.count != 1 {
      throw CloudError.http(404)
    }
    let current = try await proveFolder(
      selected, trail: file.parentTrail, verifyEveryParent: true, credential: credential,
      requireCurrent: requireCurrent)
    guard let entry = current.entries.first(where: { $0.location.matches(file.location) }),
      !current.trail.contains(where: { $0.id == entry.location.id }),
      let expected = ReceivedShareImageExpectation(entry)
    else { throw CloudError.http(404) }
    let authorization = try credential.header()
    try await current.proof.requireFileRead(
      entry.location, driveID: current.driveID, authorization: authorization,
      requireCurrent: requireCurrent)
    return try await expected.read(
      transport: downloadTransport, authorization: authorization, requireCurrent: requireCurrent)
  }

  private struct ProvedFolder: Sendable {
    let share: ReceivedShare
    let driveID: String
    let proof: ReceivedShareFolderProof
    let trail: [ReceivedShareDAV.Location]
    let entries: [ReceivedShareDAV.Entry]
    let rootAllowsUpload: Bool

    func allowsUpload(
      credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void
    ) async throws -> Bool {
      guard !share.isHidden, let folder = trail.last else { return false }
      if trail.count == 1 { return rootAllowsUpload }
      return try await proof.folderAllowsUpload(
        folder, driveID: driveID, authorization: credential.header(), requireCurrent: requireCurrent
      )
    }
  }

  private func proveFolder(
    _ selected: ReceivedShare, trail: [ReceivedShareDAV.Location], verifyEveryParent: Bool,
    credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void
  ) async throws -> ProvedFolder {
    try Task.checkCancellation()
    guard selected.isFolder, !selected.selection.isDeleted,
      selected.selection.accountID == Data(account.id.utf8),
      selected.selection.server == Data(account.server.absoluteString.utf8)
    else { throw CloudError.http(404) }
    let current = try await list(credential: credential, requireCurrent: requireCurrent)
      .first { $0.id == selected.id }
    guard let current, current.isFolder, current.selection == selected.selection else {
      throw CloudError.http(404)
    }
    guard !current.name.lowercased().hasSuffix(".vault") else {
      throw CloudError.vaultUnsupported
    }
    let remoteID = String(decoding: current.selection.remoteID, as: UTF8.self)
    guard let drive = current.selection.driveID else { throw CloudError.invalidResponse }
    let driveID = String(decoding: drive, as: UTF8.self)
    let proof = ReceivedShareFolderProof(
      client: self, policy: try EndpointPolicy(server: account.server))
    let result = try await proof.browse(
      driveID: driveID, remoteID: remoteID, discoveryURL: current.selection.advertisedURL,
      trail: trail, verifyEveryParent: verifyEveryParent, authorization: credential.header(),
      requireCurrent: requireCurrent)
    return ProvedFolder(
      share: current, driveID: driveID, proof: proof, trail: result.trail, entries: result.entries,
      rootAllowsUpload: result.rootAllowsUpload)
  }
}
