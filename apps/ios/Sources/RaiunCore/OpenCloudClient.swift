import Foundation

public enum UploadCondition: Sendable {
  case createOnly
  case replace(expectedETag: String)
}

public enum OrdinaryPlacementError: Error, Equatable, Sendable, LocalizedError {
  case encryptedTree, unverifiedMetadata, treeLimit

  public var errorDescription: String? {
    switch self {
    case .encryptedTree:
      "This folder contains an encrypted location. Use a vault client to copy or move it."
    case .unverifiedMetadata:
      "The server did not return enough information to check this location safely. Refresh or choose another location."
    case .treeLimit:
      "This folder is too large or deep to check safely. Choose a smaller folder."
    }
  }
}

public enum VerifiedFolderCreationError: Error, Equatable, Sendable, LocalizedError {
  /// The server refused a create-only request because the parent or target changed.
  case conflict
  /// MKCOL may have reached the server, but the requested folder was not verified afterward.
  case outcomeUncertain

  public var errorDescription: String? {
    switch self {
    case .conflict:
      "The parent or folder changed. Refresh this location before choosing again."
    case .outcomeUncertain:
      "The folder may have been created. Refresh this location before trying again."
    }
  }
}

/// Ordinary file operations and vault discovery. Decryption uses a separate authenticated boundary.
public struct OpenCloudClient: Sendable {
  public let account: CloudAccount
  let transport: any HTTPTransport
  private let networkPolicy: HTTPNetworkPolicy

  public init(
    account: CloudAccount, transport: any HTTPTransport = URLSessionTransport(),
    networkPolicy: HTTPNetworkPolicy = .standard
  ) {
    self.account = account
    self.transport = transport
    self.networkPolicy = networkPolicy
  }

  func scoped(
    to requireCurrent: @escaping @Sendable () async throws -> Void,
    requireExactResponseURL: Bool = false
  ) -> OpenCloudClient {
    OpenCloudClient(
      account: account,
      transport: ScopedReadTransport(
        base: transport, requireCurrent: requireCurrent,
        requireExactResponseURL: requireExactResponseURL),
      networkPolicy: networkPolicy)
  }

  public func listSpaces(credential: AccessCredential) async throws -> [CloudSpace] {
    try await listSpaces(credential: credential, requireCurrent: nil)
  }

  func listSpaces(
    credential: AccessCredential,
    requireCurrent: (@Sendable () async throws -> Void)?
  ) async throws -> [CloudSpace] {
    try await listGraphSpaces(
      credential: credential, requireCompleteResponse: requireCurrent != nil,
      requireCurrent: requireCurrent
    ) { drive, policy in try Self.ordinarySpace(drive, policy: policy) }
  }

  func listSpacesWithRawProjectDescription(
    _ captured: CloudSpace, credential: AccessCredential,
    requireCurrent: (@Sendable () async throws -> Void)?
  ) async throws -> (spaces: [CloudSpace], description: SpaceMembersParser.RawDescription) {
    let policy = try EndpointPolicy(server: account.server)
    var descriptions = [SpaceMembersParser.RawDescription]()
    let spaces: [CloudSpace] = try await listGraphSpaces(
      credential: credential, requireCompleteResponse: true, requireCurrent: requireCurrent,
      inspectPage: { response in
        if let description = try SpaceMembersParser.projectDescriptionIfPresent(
          response, captured: captured, policy: policy)
        {
          descriptions.append(description)
        }
      },
      project: { drive, policy in try Self.ordinarySpace(drive, policy: policy) })
    guard descriptions.count == 1, let description = descriptions.first else {
      throw CloudError.invalidResponse
    }
    return (spaces, description)
  }

  func listSpacesWithRawProjectQuota(
    _ captured: CloudSpace, credential: AccessCredential,
    requireCurrent: (@Sendable () async throws -> Void)?
  ) async throws -> (spaces: [CloudSpace], quota: SpaceMembersParser.RawQuota) {
    let policy = try EndpointPolicy(server: account.server)
    var quotas = [SpaceMembersParser.RawQuota]()
    let spaces: [CloudSpace] = try await listGraphSpaces(
      credential: credential, requireCompleteResponse: true, requireCurrent: requireCurrent,
      inspectPage: { response in
        if let quota = try SpaceMembersParser.projectQuotaIfPresent(
          response, captured: captured, policy: policy)
        {
          quotas.append(quota)
        }
      },
      project: { drive, policy in try Self.ordinarySpace(drive, policy: policy) })
    guard quotas.count == 1, let quota = quotas.first else { throw CloudError.invalidResponse }
    return (spaces, quota)
  }

  func confirmOrdinaryVaultSpace(
    _ captured: CloudSpace, credential: AccessCredential
  ) async throws -> CloudSpace {
    guard try await matchesOrdinarySpace(captured, credential: credential, admits: { _ in true })
    else { throw EncryptedSpaceProofError.staleLocator }
    return captured
  }

  /// Verify the origin of a local draft. This proves where the draft starts,
  /// without granting authority for a subsequent upload.
  public func verifyNewTextDraftFolder(
    _ folder: URL, expectedID: String, in space: CloudSpace, credential: AccessCredential
  ) async throws {
    _ = try await verifiedOrdinaryFolderBreadcrumbs(
      folder, expectedID: expectedID, in: space, credential: credential)
  }

  func verifiedOrdinaryFolderBreadcrumbs(
    _ folder: URL, expectedID: String, in space: CloudSpace, credential: AccessCredential,
    requiresCreationPermission: Bool = false, requiresWorkflowSpace: Bool = false
  ) async throws -> [SearchBreadcrumb] {
    guard !expectedID.isEmpty else { throw CloudError.invalidResponse }
    try EndpointPolicy(server: account.server).resource(folder, in: space.davRoot)
    guard
      try await matchesOrdinarySpace(
        space, credential: credential, requiresUniqueSpaceID: requiresWorkflowSpace,
        admits: { drive in
          guard drive.driveType?.isPersonalOrProject == true, drive.root?.deleted?.state == nil
          else { return false }
          if !requiresWorkflowSpace { return true }
          return (drive.driveType?.isPersonal == true) == (space.isPersonal == true)
        })
    else { throw OrdinaryPlacementError.unverifiedMetadata }
    let breadcrumbs = try await exactOrdinaryFolderBreadcrumbs(
      folder, expectedID: expectedID, in: space, credential: credential,
      requiresCreationPermission: requiresCreationPermission)
    try Task.checkCancellation()
    return breadcrumbs
  }

  /// Draft packages never go to a shared project, even if its root previously
  /// appeared as Personal. Check every Graph page and the live DAV root.
  public func verifyDraftHandoffRoot(
    _ space: CloudSpace, credential: AccessCredential
  ) async throws {
    guard space.isPersonal == true, space.isProject != true,
      try await matchesOrdinarySpace(
        space, credential: credential, personalOnly: true,
        admits: { $0.driveType?.isPersonal == true && $0.root?.deleted == nil })
    else { throw OrdinaryPlacementError.unverifiedMetadata }
    try await checkExactOrdinaryFolder(
      space.davRoot, expectedID: space.rootItemID, in: space, credential: credential)
    try Task.checkCancellation()
  }

  private func matchesOrdinarySpace(
    _ captured: CloudSpace, credential: AccessCredential, personalOnly: Bool = false,
    requiresUniqueSpaceID: Bool = false,
    admits: (Drive) -> Bool
  ) async throws -> Bool {
    // Include encrypted and trashed entries in the uniqueness check. A second
    // drive must not be able to advertise the same physical DAV root.
    let matches: [(id: String, root: DriveRoot, ordinary: Bool)] = try await listGraphSpaces(
      credential: credential, requireCompleteResponse: true
    ) { drive, policy in
      // A second Personal drive or a duplicate identifier makes the target ambiguous.
      let candidate =
        (personalOnly && drive.driveType?.isPersonal == true)
        || ((personalOnly || requiresUniqueSpaceID)
          && drive.id.utf8.elementsEqual(captured.id.utf8))
      guard let root = drive.root else {
        if candidate { throw OrdinaryPlacementError.unverifiedMetadata }
        return nil
      }
      let rootParts = root.webDavUrl.cloudPathSegments
      let capturedParts = captured.davRoot.cloudPathSegments
      guard rootParts.count == capturedParts.count,
        zip(rootParts, capturedParts).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) })
      else {
        if candidate { throw OrdinaryPlacementError.unverifiedMetadata }
        return nil
      }
      try policy.davRoot(root.webDavUrl)
      return (
        drive.id, root,
        !drive.isVault && !drive.name.isEmpty && root.deleted?.state != "trashed" && admits(drive)
      )
    }
    guard matches.count == 1, let current = matches.first, current.ordinary else { return false }
    return current.id.utf8.elementsEqual(captured.id.utf8)
      && current.root.id.utf8.elementsEqual(captured.rootItemID.utf8)
      && EncryptedRootMetadata.sameCollection(current.root.webDavUrl, captured.davRoot)
  }

  public func listEncryptedSpaces(credential: AccessCredential) async throws
    -> [EncryptedSpaceLocator]
  {
    try await listGraphSpaces(credential: credential, requireCompleteResponse: true) {
      drive, policy in
      guard drive.isVault else { return nil }
      guard let root = drive.root,
        [account.id, drive.id, drive.name, root.id].allSatisfy({
          !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 4_096
            && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        }), root.webDavUrl.absoluteString.utf8.count <= 16_384
      else { throw CloudError.invalidResponse }
      if root.deleted?.state == "trashed" { return nil }
      try policy.davRoot(root.webDavUrl)
      let project = drive.driveType?.isProject == true
      return EncryptedSpaceLocator(
        accountID: account.id, server: account.server, id: drive.id, name: drive.name,
        rootItemID: root.id, advertisedRoot: root.webDavUrl,
        projectPresentation: project ? drive.presentation : nil, isProject: project)
    }
  }

  /// Complete, bounded discovery for an unlocked vault. Only the selected
  /// project may supply the reviewed fields. Reject duplicate IDs and aliased
  /// DAV roots, including an alias on a later page.
  func verifyEncryptedProject(
    _ vault: EncryptedSpaceMembership, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void,
    checkFields: @escaping ([String: Any]) throws -> Void = { _ in }
  ) async throws {
    let policy = try EndpointPolicy(server: account.server)
    let captured = vault.space
    guard vault.locator.accountID.utf8.elementsEqual(account.id.utf8),
      vault.locator.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw EncryptedSpaceProofError.staleLocator }
    try policy.davRoot(captured.davRoot)
    let matches: [Bool] = try await listGraphSpaces(
      credential: credential, requireCompleteResponse: true, requireCurrent: requireCurrent,
      inspectPage: { response in
        if let row = try SpaceMembersParser.projectRowIfPresent(
          response, captured: captured, policy: policy, vault: vault)
        {
          try checkFields(row)
        }
      },
      project: { drive, _ in
        let selected = drive.id.utf8.elementsEqual(captured.id.utf8)
        let sameRoot =
          drive.root.map { EncryptedRootMetadata.sameCollection($0.webDavUrl, captured.davRoot) }
          == true
        guard selected || sameRoot else { return nil }
        guard selected, sameRoot, drive.driveType?.isProject == true, drive.isVault,
          drive.root?.deleted == nil,
          drive.root?.id.utf8.elementsEqual(captured.rootItemID.utf8) == true,
          drive.name.utf8.elementsEqual(captured.name.utf8)
        else { throw EncryptedSpaceProofError.staleLocator }
        return true
      })
    guard matches.count == 1 else { throw EncryptedSpaceProofError.staleLocator }
    try await vault.recheck(
      captured, account: account, credential: credential, transport: transport,
      requireCurrent: requireCurrent)
  }

  func verifiedCreatedProjectSpace(
    _ receipt: CloudSpace, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> CloudSpace? {
    let matches: [(drive: Drive, root: DriveRoot)] = try await listGraphSpaces(
      credential: credential, requireCompleteResponse: true, requireCurrent: requireCurrent
    ) { drive, policy in
      guard let root = drive.root else { return nil }
      let sameID = drive.id.utf8.elementsEqual(receipt.id.utf8)
      let actual = root.webDavUrl.cloudPathSegments
      let expected = receipt.davRoot.cloudPathSegments
      let sameDAVPath =
        actual.count == expected.count
        && zip(actual, expected).allSatisfy { $0.0.utf8.elementsEqual($0.1.utf8) }
      guard sameID || sameDAVPath else { return nil }
      try policy.davRoot(root.webDavUrl)
      return (drive, root)
    }
    guard matches.count == 1, let (drive, root) = matches.first,
      drive.driveType?.isProject == true, drive.contentType == nil, root.deleted == nil,
      drive.id.utf8.elementsEqual(receipt.id.utf8),
      drive.name.utf8.elementsEqual(receipt.name.utf8),
      root.id.utf8.elementsEqual(receipt.rootItemID.utf8),
      root.webDavUrl.absoluteString.utf8.elementsEqual(receipt.davRoot.absoluteString.utf8)
    else { return nil }
    return receipt
  }

  private func listGraphSpaces<Space>(
    credential: AccessCredential, requireCompleteResponse: Bool = false,
    requireCurrent: (@Sendable () async throws -> Void)? = nil,
    inspectPage: ((HTTPResponse) throws -> Void)? = nil,
    project: (Drive, EndpointPolicy) throws -> Space?
  ) async throws -> [Space] {
    let policy = try EndpointPolicy(server: account.server)
    var next: URL? = policy.graphEndpoint()
    var visited = Set<URL>()
    var ids = Set<String>()
    var spaces: [Space] = []
    while let url = next {
      try Task.checkCancellation()
      try policy.graphPage(url)
      let maximumPages = requireCurrent == nil ? 1_000 : 32
      guard visited.insert(url).inserted, visited.count <= maximumPages else {
        throw CloudError.invalidResponse
      }
      if let requireCurrent { try await requireCurrent() }
      let response = try await execute(
        request(url, method: "GET", credential: credential), expected: [200])
      if let requireCurrent {
        try await requireCurrent()
        guard response.url?.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) == true
        else { throw CloudError.invalidResponse }
      }
      if requireCompleteResponse, response.contentRange != nil { throw CloudError.invalidResponse }
      try inspectPage?(response)
      let page: DrivePage
      do { page = try JSONDecoder().decode(DrivePage.self, from: response.body) } catch {
        throw CloudError.invalidResponse
      }
      for drive in page.value {
        try Task.checkCancellation()
        guard !drive.id.isEmpty, ids.insert(drive.id).inserted, ids.count <= 100_000 else {
          throw CloudError.invalidResponse
        }
        if let space = try project(drive, policy) { spaces.append(space) }
      }
      if let link = page.nextLink {
        guard !link.isEmpty, let resolved = URL(string: link, relativeTo: url)?.absoluteURL else {
          throw CloudError.invalidResponse
        }
        try policy.graphPage(resolved)
        next = resolved
      } else {
        next = nil
      }
    }
    try Task.checkCancellation()
    return spaces
  }

  private static func ordinarySpace(_ drive: Drive, policy: EndpointPolicy) throws -> CloudSpace? {
    guard !drive.isVault else { return nil }
    guard let root = drive.root, !drive.name.isEmpty, !root.id.isEmpty else {
      throw CloudError.invalidResponse
    }
    if root.deleted?.state == "trashed" { return nil }
    try policy.davRoot(root.webDavUrl)
    return CloudSpace(
      id: drive.id, name: drive.name, davRoot: root.webDavUrl, rootItemID: root.id,
      isProject: drive.driveType?.isProject, isPersonal: drive.driveType?.isPersonal,
      presentation: drive.presentation)
  }

  public func children(
    in space: CloudSpace, folder: URL? = nil,
    credential: AccessCredential
  ) async throws -> [CloudItem] {
    let url = folder ?? space.davRoot
    return try await listing(
      url, space: space, children: true,
      expectedID: url.cloudPathSegments == space.davRoot.cloudPathSegments ? space.rootItemID : nil,
      credential: credential, includeCreationDate: true)
  }

  /// Read-only duplicate hints for the displayed files of one ordinary folder.
  public func compareCloudFiles(
    _ files: [CloudItem], folder: URL, folderID: String, in space: CloudSpace,
    credential: AccessCredential, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> CloudDuplicateReport {
    try Task.checkCancellation()
    try await requireCurrent()
    let review = try CloudDuplicateReview(
      files, folder: folder, space: space, policy: EndpointPolicy(server: account.server))
    if review.candidates.isEmpty { return try review.report() }
    let scoped = OpenCloudClient(
      account: account,
      transport: ScopedReadTransport(base: transport, requireCurrent: requireCurrent),
      networkPolicy: networkPolicy)
    try await scoped.verifyNewTextDraftFolder(
      folder, expectedID: folderID, in: space, credential: credential)
    _ = try await scoped.listing(
      folder, space: space, children: true, expectedID: folderID, credential: credential,
      requireExactSelf: true, inspectChecksums: review.accept)
    let report = try review.report()
    try await requireCurrent()
    try Task.checkCancellation()
    return report
  }

  /// Plans one explicit foreground download without reading file content or saving state.
  /// The owner must keep its account, scene and lock admission current throughout.
  public func reviewOrdinaryFolderOffline(
    _ root: CloudItem, in space: CloudSpace, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> OrdinaryFolderOfflineReview {
    try Task.checkCancellation()
    try await requireCurrent()
    guard root.isFolder, !root.isEncryptedBoundary, !root.id.isEmpty else {
      throw OrdinaryPlacementError.unverifiedMetadata
    }
    let version = try Self.strongETag(root.etag)
    let scoped = scoped(to: requireCurrent)
    try await scoped.verifyNewTextDraftFolder(
      root.url, expectedID: root.id, in: space, credential: credential)
    let current = try await scoped.listing(
      root.url, space: space, children: false, expectedID: root.id,
      credential: credential, requireOrdinaryMetadata: true, requireExactSelf: true)
    guard current.count == 1, current[0].isFolder,
      current[0].etag.map({ Data($0.utf8) }) == Data(version.utf8)
    else { throw CloudError.preconditionRequired }
    let review = try await OrdinaryFolderOfflineReview.collect(
      accountID: account.id, space: space, root: root
    ) { directory in
      try await scoped.listing(
        directory.url, space: space, children: true, expectedID: directory.id,
        credential: credential, requireOrdinaryMetadata: true, requireExactSelf: true,
        includeCreationDate: true, completeInventory: true)
    }
    // Recheck the selected folder after planning. This cannot attest an atomic
    // subtree snapshot; each later content read still checks its own version.
    let finalRoot = try await scoped.listing(
      root.url, space: space, children: false, expectedID: root.id,
      credential: credential, requireOrdinaryMetadata: true, requireExactSelf: true)
    guard finalRoot.count == 1, finalRoot[0].isFolder,
      finalRoot[0].etag.map({ Data($0.utf8) }) == Data(version.utf8)
    else { throw CloudError.preconditionRequired }
    try Task.checkCancellation()
    try await requireCurrent()
    try Task.checkCancellation()
    return review
  }

  /// Finds a pinned folder at its reviewed location, then builds a new bounded
  /// foreground download manifest. Stored metadata is only a lookup hint.
  public func reviewPinnedFolderOffline(
    _ pin: OfflineFolderPin, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> OrdinaryFolderOfflineReview {
    try Task.checkCancellation()
    try await requireCurrent()
    guard pin.accountID.utf8.elementsEqual(account.id.utf8) else {
      throw SearchHydrationError.invalidLocator
    }
    try pin.validate()
    try EndpointPolicy(server: account.server).sameOrigin(pin.folderURL)
    let scopedTransport = ScopedReadTransport(base: transport, requireCurrent: requireCurrent)
    let scoped = OpenCloudClient(
      account: account, transport: scopedTransport, networkPolicy: networkPolicy)
    let discovered = try await scoped.listSpaces(
      credential: credential, requireCurrent: requireCurrent)
    let matches = discovered.filter { $0.id.utf8.elementsEqual(pin.spaceID.utf8) }
    guard matches.count == 1, let space = matches.first,
      space.isPersonal == true || space.isProject == true
    else { throw SearchHydrationError.invalidLocator }
    let locator = SearchLocator(
      accountID: account.id, space: space, resourceID: pin.folderID,
      url: pin.folderURL, name: pin.displayName, isFolder: true)
    let location = try await SearchHydrator(
      account: account, transport: scopedTransport, networkPolicy: networkPolicy
    )
    .resolve(locator, credential: credential)
    try await requireCurrent()
    guard location.item.url.absoluteString.utf8.elementsEqual(pin.folderURL.absoluteString.utf8),
      location.space.id.utf8.elementsEqual(pin.spaceID.utf8),
      location.item.id.utf8.elementsEqual(pin.folderID.utf8),
      location.item.isFolder, !location.item.isEncryptedBoundary
    else { throw SearchHydrationError.staleResource }
    return try await reviewOrdinaryFolderOffline(
      location.item, in: location.space, credential: credential, requireCurrent: requireCurrent)
  }

  /// Discover folder vaults separately from ordinary Files and write destinations.
  public func encryptedFolders(
    at parent: URL, parentID: String, in space: CloudSpace, credential: AccessCredential
  ) async throws -> [EncryptedFolderLocator] {
    let current = try await confirmOrdinaryVaultSpace(space, credential: credential)
    try await checkExactOrdinaryFolder(
      parent, expectedID: parentID, in: current, credential: credential)
    let items = try await listing(
      parent, space: current, children: true, expectedID: parentID, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true, encryptedFoldersOnly: true)
    try Task.checkCancellation()
    guard items.count <= 512 else { throw CloudError.responseTooLarge }
    return items.map {
      EncryptedFolderLocator(
        accountID: account.id, server: account.server, space: current, parent: parent,
        parentID: parentID, target: $0.url, targetID: $0.id)
    }
  }

  /// Check the directory's own DAV identity in the same response as its children.
  public func verifiedFolderChildren(
    at folder: URL, expectedID: String, in space: CloudSpace, credential: AccessCredential
  ) async throws -> [CloudItem] {
    guard !expectedID.isEmpty else { throw CloudError.invalidResponse }
    return try await listing(
      folder, space: space, children: true, expectedID: expectedID, credential: credential)
  }

  /// Reauthorize just one previously browsed ordinary folder for the current gallery page.
  public func galleryChildren(
    at folder: URL, expectedID: String, in space: CloudSpace, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> [CloudItem] {
    let reader = scoped(to: requireCurrent, requireExactResponseURL: true)
    try await reader.verifyNewTextDraftFolder(
      folder, expectedID: expectedID, in: space, credential: credential)
    let items = try await reader.listing(
      folder, space: space, children: true, expectedID: expectedID, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true)
    try await requireCurrent()
    return items
  }

  public func childURL(name: String, parent: URL, in space: CloudSpace) throws -> URL {
    try EndpointPolicy(server: account.server).child(
      name: name, parent: parent, root: space.davRoot)
  }

  public func createFolder(
    name: String, in space: CloudSpace, parent: URL? = nil,
    credential: AccessCredential
  ) async throws {
    let parentURL = parent ?? space.davRoot
    let destination = try childURL(name: name, parent: parentURL, in: space)
    try await requireFolder(parentURL, space: space, credential: credential)
    _ = try await execute(
      request(destination, method: "MKCOL", credential: credential), expected: [201])
  }

  /// Creates one child of the exact reviewed ordinary parent and returns it only after
  /// a unique, fresh DAV read verifies its identity. The server does not provide an
  /// atomic condition tying MKCOL to the parent's ID, so the parent is checked on both
  /// sides of the mutation. A replacement during the request makes the outcome uncertain.
  public func createVerifiedFolder(
    name: String, parent: URL, expectedParentID: String, in space: CloudSpace,
    credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> CloudItem {
    guard !expectedParentID.isEmpty else { throw CloudError.invalidResponse }
    let child = try childURL(name: name, parent: parent, in: space)
    let mutation = try request(child, method: "MKCOL", credential: credential)
    try await requireCurrent()
    try await requireFolder(
      parent, expectedID: expectedParentID, space: space, credential: credential,
      requireOrdinaryMetadata: true)
    try await requireCurrent()
    try Task.checkCancellation()

    do {
      _ = try await execute(mutation, expected: [201])
    } catch let error as CloudError where error == .http(405) || error == .http(409) {
      throw VerifiedFolderCreationError.conflict
    } catch {
      // Cancellation, transport loss, an unexpected status, or an unreadable success
      // response cannot prove that the server did not create the folder.
      throw VerifiedFolderCreationError.outcomeUncertain
    }

    do {
      try await requireCurrent()
      try await requireFolder(
        parent, expectedID: expectedParentID, space: space, credential: credential,
        requireOrdinaryMetadata: true)
      try await requireCurrent()
      let matches = try await listing(
        child, space: space, children: false, expectedID: nil, credential: credential,
        requireOrdinaryMetadata: true, requireExactSelf: true)
      try await requireCurrent()
      guard matches.count == 1, let created = matches.first,
        created.isFolder, !created.isEncryptedBoundary, !created.id.isEmpty,
        !created.id.utf8.elementsEqual(expectedParentID.utf8),
        EncryptedRootMetadata.sameCollection(created.url, child),
        created.name.utf8.elementsEqual(name.utf8)
      else { throw CloudError.invalidResponse }
      return created
    } catch {
      throw VerifiedFolderCreationError.outcomeUncertain
    }
  }

  public func rename(
    item: CloudItem, name: String, in space: CloudSpace,
    credential: AccessCredential
  ) async throws {
    let destination = try childURL(
      name: name, parent: item.url.deletingLastPathComponent(), in: space)
    try await move(item: item, to: destination, in: space, credential: credential)
  }

  /// MOVE asks the server to preserve an existing destination and check the observed source version.
  public func move(
    item: CloudItem, to destination: URL, in space: CloudSpace,
    credential: AccessCredential
  ) async throws {
    try await move(
      item: item, to: destination, sourceSpace: space,
      destinationSpace: space, credential: credential)
  }

  /// The destination is the final child URL within an ordinary folder of this account.
  /// Server support and enforcement remain required; no fallback retries the mutation.
  public func move(
    item: CloudItem, to destination: URL, sourceSpace: CloudSpace, destinationSpace: CloudSpace,
    credential: AccessCredential
  ) async throws {
    try await place(
      item: item, to: destination, sourceSpace: sourceSpace,
      destinationSpace: destinationSpace, method: .move, credential: credential)
  }

  public func copy(
    item: CloudItem, to destination: URL, in space: CloudSpace,
    credential: AccessCredential
  ) async throws {
    try await copy(
      item: item, to: destination, sourceSpace: space,
      destinationSpace: space, credential: credential)
  }

  /// COPY asks the server to preserve an existing destination, including across Spaces.
  public func copy(
    item: CloudItem, to destination: URL, sourceSpace: CloudSpace, destinationSpace: CloudSpace,
    credential: AccessCredential
  ) async throws {
    try await place(
      item: item, to: destination, sourceSpace: sourceSpace,
      destinationSpace: destinationSpace, method: .copy, credential: credential)
  }

  private enum PlacementMethod: String {
    case copy = "COPY"
    case move = "MOVE"
  }

  private func place(
    item: CloudItem, to destination: URL, sourceSpace: CloudSpace, destinationSpace: CloudSpace,
    method: PlacementMethod, credential: AccessCredential
  ) async throws {
    try Task.checkCancellation()
    try validateItem(item, space: sourceSpace)
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(destination, in: destinationSpace.davRoot, allowRoot: false)
    try EndpointPolicy.validateName(destination.lastPathComponent)
    guard destination.cloudPathSegments != item.url.cloudPathSegments,
      !(item.isFolder && destination.cloudPathSegments.starts(with: item.url.cloudPathSegments))
    else { throw CloudError.invalidEndpoint }
    try await requireCurrent(
      item, space: sourceSpace, credential: credential, requireOrdinaryMetadata: true)
    if item.isFolder {
      try await requireOrdinaryTree(item, space: sourceSpace, credential: credential)
    }
    try await requireFolder(
      destination.deletingLastPathComponent(), space: destinationSpace, credential: credential,
      requireOrdinaryMetadata: true)
    try Task.checkCancellation()
    var mutation = try request(item.url, method: method.rawValue, credential: credential)
    mutation.setValue(try Self.strongETag(item.etag), forHTTPHeaderField: "If-Match")
    mutation.setValue("F", forHTTPHeaderField: "Overwrite")
    mutation.setValue(destination.absoluteString, forHTTPHeaderField: "Destination")
    mutation.setValue("infinity", forHTTPHeaderField: "Depth")
    _ = try await execute(mutation, expected: [201, 204])
  }

  public func delete(item: CloudItem, in space: CloudSpace, credential: AccessCredential)
    async throws
  {
    try await requireCurrent(item, space: space, credential: credential)
    var mutation = try request(item.url, method: "DELETE", credential: credential)
    mutation.setValue(try Self.strongETag(item.etag), forHTTPHeaderField: "If-Match")
    _ = try await execute(mutation, expected: [200, 204])
  }

  /// Callers stream into account-owned private staging and verify the expected size/version.
  public func downloadRequest(
    for item: CloudItem, in space: CloudSpace,
    credential: AccessCredential
  ) throws -> URLRequest {
    try validateItem(item, space: space)
    guard !item.isFolder, let size = item.size, size >= 0 else { throw CloudError.invalidResponse }
    var download = try request(item.url, method: "GET", credential: credential)
    download.setValue(try Self.strongETag(item.etag), forHTTPHeaderField: "If-Match")
    download.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    return download
  }

  /// Refreshes Space, ordinary ancestors and exact captured file identity/version
  /// before returning a conditional GET. This does not download bytes or attest
  /// an atomic server subtree; the response must still pass FileDownloader checks.
  public func checkedDownloadRequest(
    for item: CloudItem, in space: CloudSpace, credential: AccessCredential,
    expectedParentID: String? = nil, expectedAncestorIDs: [Data]? = nil,
    requireCurrent: (@Sendable () async throws -> Void)? = nil
  ) async throws -> URLRequest {
    try await requireCurrent?()
    try Task.checkCancellation()
    let capturedRequest = try downloadRequest(for: item, in: space, credential: credential)
    guard !account.id.isEmpty, !item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      item.id.utf8.count <= 4_096,
      !item.id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidEndpoint }
    let locator = SearchLocator(
      accountID: account.id, space: space, resourceID: item.id, url: item.url,
      name: item.name, isFolder: false)
    let readTransport: any HTTPTransport
    if let requireCurrent {
      readTransport = ScopedReadTransport(base: transport, requireCurrent: requireCurrent)
    } else {
      readTransport = transport
    }
    let location = try await SearchHydrator(
      account: account, transport: readTransport, networkPolicy: networkPolicy
    )
    .resolve(locator, credential: credential)
    try await requireCurrent?()
    try Task.checkCancellation()
    let current = try Self.strongETag(location.item.etag)
    guard let captured = capturedRequest.value(forHTTPHeaderField: "If-Match"),
      current.utf8.elementsEqual(captured.utf8), location.item.size == item.size,
      expectedParentID.map({ expected in
        location.breadcrumbs.last?.itemID.utf8.elementsEqual(expected.utf8) == true
      }) ?? true,
      expectedAncestorIDs.map({ expected in
        !expected.isEmpty
          && location.breadcrumbs.suffix(expected.count).map { Data($0.itemID.utf8) } == expected
      }) ?? true
    else { throw CloudError.preconditionRequired }
    return capturedRequest
  }

  /// A browser editor receives an item ID, so require explicit ordinary marker
  /// evidence for its path as well as the current source version and identity.
  func checkOrdinaryDocumentAppItem(
    _ item: CloudItem, in space: CloudSpace, credential: AccessCredential
  ) async throws {
    _ = try await checkedDownloadRequest(for: item, in: space, credential: credential)
    try await checkOrdinaryUploadFolder(
      item.url.deletingLastPathComponent(), in: space, credential: credential)
    try await requireCurrent(
      item, space: space, credential: credential, requireOrdinaryMetadata: true)
    try Task.checkCancellation()
  }

  /// Request construction does not send bytes or claim server-side conditional PUT support.
  /// Create-only callers must HEAD first and require 404, as Android does. A racing create
  /// still depends on the server enforcing If-None-Match. No unconditional overwrite exists.
  public func uploadRequest(
    to destination: URL, in space: CloudSpace, length: Int64,
    contentType: String, condition: UploadCondition,
    credential: AccessCredential
  ) throws -> URLRequest {
    try EndpointPolicy(server: account.server).resource(
      destination, in: space.davRoot, allowRoot: false)
    guard length >= 0, !contentType.isEmpty,
      !contentType.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidResponse }
    var upload = try request(destination, method: "PUT", credential: credential)
    upload.setValue(String(length), forHTTPHeaderField: "Content-Length")
    upload.setValue(contentType, forHTTPHeaderField: "Content-Type")
    switch condition {
    case .createOnly: upload.setValue("*", forHTTPHeaderField: "If-None-Match")
    case .replace(let etag):
      upload.setValue(try Self.strongETag(etag), forHTTPHeaderField: "If-Match")
    }
    return upload
  }

  /// Rechecks the captured ordinary folder and its ancestors before admitting
  /// a generated scan. The checks do not hold a server-side directory lock.
  public func checkOrdinaryUploadFolder(
    _ folder: URL, expectedID: String? = nil, in space: CloudSpace, credential: AccessCredential
  ) async throws {
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(folder, in: space.davRoot)
    let ancestors = folder.cloudPathSegments.dropFirst(space.davRoot.cloudPathSegments.count)
    guard ancestors.count <= 32 else { throw CloudError.invalidEndpoint }
    var parent = space.davRoot
    try await requireFolder(
      parent, expectedID: ancestors.isEmpty ? expectedID : nil, space: space,
      credential: credential, requireOrdinaryMetadata: true)
    for (index, segment) in ancestors.enumerated() {
      try Task.checkCancellation()
      parent = try childURL(name: segment, parent: parent, in: space)
      let folderID = index == ancestors.count - 1 ? expectedID : nil
      try await requireFolder(
        parent, expectedID: folderID, space: space, credential: credential,
        requireOrdinaryMetadata: true)
    }
  }

  func checkExactOrdinaryFolder(
    _ folder: URL, expectedID: String, in space: CloudSpace, credential: AccessCredential
  ) async throws {
    _ = try await exactOrdinaryFolderBreadcrumbs(
      folder, expectedID: expectedID, in: space, credential: credential,
      requiresCreationPermission: false)
  }

  private func exactOrdinaryFolderBreadcrumbs(
    _ folder: URL, expectedID: String, in space: CloudSpace, credential: AccessCredential,
    requiresCreationPermission: Bool
  ) async throws -> [SearchBreadcrumb] {
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(folder, in: space.davRoot)
    let ancestors = folder.cloudPathSegments.dropFirst(space.davRoot.cloudPathSegments.count)
    guard ancestors.count <= 32 else { throw CloudError.invalidEndpoint }
    var path = [space.davRoot]
    for segment in ancestors {
      path.append(try childURL(name: segment, parent: path[path.count - 1], in: space))
    }
    guard EncryptedRootMetadata.sameCollection(path[path.count - 1], folder) else {
      throw EncryptedSpaceProofError.staleLocator
    }
    var breadcrumbs: [SearchBreadcrumb] = []
    for (index, url) in path.enumerated() {
      let items = try await listing(
        url, space: space, children: false, expectedID: index == 0 ? space.rootItemID : nil,
        credential: credential, requireOrdinaryMetadata: true, requireExactSelf: true)
      // A root parent may be captured from Graph before DAV supplies its full ID.
      // The listing already verified the exact root path and any repeated root ID.
      let targetIsGraphRoot = index == 0 && expectedID.utf8.elementsEqual(space.rootItemID.utf8)
      guard items.count == 1, let actual = items.first, actual.isFolder,
        index != path.count - 1 || targetIsGraphRoot
          || actual.id.utf8.elementsEqual(expectedID.utf8)
      else { throw CloudError.invalidResponse }
      // OpenCloud's DAV folder creation right is advertised as CK.
      if requiresCreationPermission, index == path.count - 1,
        actual.permissions?.contains("CK") != true
      {
        throw WorkflowFolderError.notWritable
      }
      breadcrumbs.append(
        SearchBreadcrumb(
          name: index == 0 ? space.name : url.lastPathComponent,
          url: index == path.count - 1 ? folder : url,
          itemID: index == 0 && index != path.count - 1 ? space.rootItemID : actual.id))
    }
    return breadcrumbs
  }

  /// Creates only missing ordinary descendants of a previously chosen backup folder.
  /// Each newly created folder must admit a fresh DAV read before use.
  public func prepareBackupUploadFolder(
    _ folder: URL, under base: URL, expectedBaseID: String? = nil, in space: CloudSpace,
    credential: AccessCredential
  ) async throws {
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(base, in: space.davRoot)
    try policy.resource(folder, in: space.davRoot)
    let baseComponents = base.cloudPathSegments
    let targetComponents = folder.cloudPathSegments
    guard targetComponents.count >= baseComponents.count,
      zip(baseComponents, targetComponents).allSatisfy({
        $0.0.utf8.elementsEqual($0.1.utf8)
      }),
      targetComponents.count - space.davRoot.cloudPathSegments.count <= 32
    else { throw CloudError.invalidEndpoint }
    try await checkOrdinaryUploadFolder(
      base, expectedID: expectedBaseID, in: space, credential: credential)
    var parent = base
    for name in targetComponents.dropFirst(baseComponents.count) {
      let child = try childURL(name: name, parent: parent, in: space)
      do {
        try await requireFolder(
          child, space: space, credential: credential, requireOrdinaryMetadata: true)
      } catch CloudError.http(404) {
        try await requireFolder(
          parent, expectedID: parent == base ? expectedBaseID : nil, space: space,
          credential: credential, requireOrdinaryMetadata: true)
        try Task.checkCancellation()
        _ = try await execute(
          request(child, method: "MKCOL", credential: credential), expected: [201])
        try await requireFolder(
          child, space: space, credential: credential, requireOrdinaryMetadata: true)
      }
      parent = child
    }
  }

  private func requireCurrent(
    _ item: CloudItem, space: CloudSpace, credential: AccessCredential,
    requireOrdinaryMetadata: Bool = false
  ) async throws {
    try validateItem(item, space: space)
    let version = try Self.strongETag(item.etag)
    let current = try await listing(
      item.url, space: space, children: false, expectedID: item.id, credential: credential,
      requireOrdinaryMetadata: requireOrdinaryMetadata)
    guard current.count == 1, current[0].etag == version, current[0].isFolder == item.isFolder
    else {
      throw CloudError.preconditionRequired
    }
  }

  private func requireFolder(
    _ url: URL, expectedID: String? = nil, space: CloudSpace, credential: AccessCredential,
    requireOrdinaryMetadata: Bool = false
  ) async throws {
    let rootID = url.cloudPathSegments == space.davRoot.cloudPathSegments ? space.rootItemID : nil
    if let rootID, let expectedID, !rootID.utf8.elementsEqual(expectedID.utf8) {
      throw CloudError.invalidResponse
    }
    let items = try await listing(
      url, space: space, children: false,
      expectedID: rootID ?? expectedID,
      credential: credential, requireOrdinaryMetadata: requireOrdinaryMetadata)
    guard items.count == 1, items[0].isFolder else { throw CloudError.invalidResponse }
  }

  /// Bounded foreground metadata preflight, not an atomic snapshot of the server tree.
  /// The final If-Match still protects only the source resource's server-enforced version.
  private func requireOrdinaryTree(
    _ source: CloudItem, space: CloudSpace, credential: AccessCredential
  ) async throws {
    let maximumEntries = 10_000
    let maximumFolders = 128
    let maximumDepth = 32
    var pending = [(item: source, depth: 0)]
    var identities: Set<String> = [source.id]
    var paths: Set<[String]> = [source.url.cloudPathSegments]
    var entries = 1
    var folders = 1
    while let directory = pending.popLast() {
      try Task.checkCancellation()
      let children = try await listing(
        directory.item.url, space: space, children: true, expectedID: directory.item.id,
        credential: credential, requireOrdinaryMetadata: true)
      for child in children {
        try Task.checkCancellation()
        guard identities.insert(child.id).inserted,
          paths.insert(child.url.cloudPathSegments).inserted
        else {
          throw OrdinaryPlacementError.unverifiedMetadata
        }
        entries += 1
        guard entries <= maximumEntries, directory.depth + 1 <= maximumDepth else {
          throw OrdinaryPlacementError.treeLimit
        }
        if child.isFolder {
          folders += 1
          guard folders <= maximumFolders else { throw OrdinaryPlacementError.treeLimit }
          pending.append((child, directory.depth + 1))
        }
      }
    }
  }

  private func validateItem(_ item: CloudItem, space: CloudSpace) throws {
    guard !item.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
    try EndpointPolicy(server: account.server).resource(
      item.url, in: space.davRoot, allowRoot: false)
  }

  func listing(
    _ url: URL, space: CloudSpace, children: Bool, expectedID: String?,
    credential: AccessCredential, requireOrdinaryMetadata: Bool = false,
    requireExactSelf: Bool = false, encryptedFoldersOnly: Bool = false,
    includeCreationDate: Bool = false, completeInventory: Bool = false,
    allowGraphRootAlias: Bool = true,
    allowEquivalentSelfEncoding: Bool = false,
    inspectChecksums: ((CloudItem, [String: String]) throws -> Void)? = nil
  ) async throws -> [CloudItem] {
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(url, in: space.davRoot)
    var propfind = try request(url, method: "PROPFIND", credential: credential)
    propfind.setValue(children ? "1" : "0", forHTTPHeaderField: "Depth")
    propfind.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    propfind.httpBody = Data(
      Self.properties(includeCreationDate: includeCreationDate, checksums: inspectChecksums != nil)
        .utf8)
    let response = try await execute(propfind, expected: [207])
    if requireExactSelf {
      guard response.contentRange == nil else { throw CloudError.invalidResponse }
    }
    if completeInventory, response.link != nil { throw CloudError.invalidResponse }
    let graphRootID: String? = expectedID.flatMap { id in
      allowGraphRootAlias && id.utf8.elementsEqual(space.rootItemID.utf8)
        && id.utf8.elementsEqual(space.id.utf8)
        ? id : nil
    }
    return try DavMultistatus.parse(
      response.body, requested: url, root: space.davRoot, policy: policy,
      children: children, expectedID: expectedID, requireOrdinaryMetadata: requireOrdinaryMetadata,
      graphRootID: graphRootID, requireExactSelf: requireExactSelf,
      encryptedFoldersOnly: encryptedFoldersOnly, completeInventory: completeInventory,
      allowEquivalentSelfEncoding: allowEquivalentSelfEncoding,
      inspectChecksums: inspectChecksums)
  }

  func request(_ url: URL, method: String, credential: AccessCredential) throws
    -> URLRequest
  {
    try EndpointPolicy(server: account.server).sameOrigin(url, allowQuery: method == "GET")
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    networkPolicy.apply(to: &request)
    return request
  }

  func execute(
    _ request: URLRequest, expected: Set<Int>,
    maximumResponseBytes: Int = DavMultistatus.maximumBytes
  ) async throws -> HTTPResponse {
    try Task.checkCancellation()
    let response: HTTPResponse
    do {
      response = try await transport.send(request, maximumResponseBytes: maximumResponseBytes)
    } catch OrdinaryFileChangeTransport.WriteError.outcomeUncertain {
      throw OrdinaryFileChangeTransport.WriteError.outcomeUncertain
    } catch is CancellationError { throw CancellationError() } catch let error as CloudError {
      throw error
    } catch { throw CloudError.network }
    guard response.body.count <= maximumResponseBytes else {
      throw CloudError.responseTooLarge
    }
    try Task.checkCancellation()
    guard expected.contains(response.status) else { throw CloudError.http(response.status) }
    return response
  }

  static func strongETag(_ value: String?) throws -> String {
    guard let value, value.utf8.count >= 2, value.first == "\"", value.last == "\"",
      value.dropFirst().dropLast().unicodeScalars.allSatisfy({ scalar in
        scalar.value == 0x21 || (0x23...0x7e).contains(scalar.value)
          || (0x80...0xff).contains(scalar.value)
      })
    else { throw CloudError.preconditionRequired }
    return value
  }

  private static func properties(includeCreationDate: Bool, checksums: Bool) -> String {
    let created = includeCreationDate ? "<d:creationdate/>" : ""
    return """
      <?xml version="1.0" encoding="utf-8"?>
      <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone"><d:prop>
      <d:resourcetype/><d:getcontentlength/><d:getcontenttype/><d:getetag/><d:getlastmodified/>\(created)
      <oc:fileid/><oc:id/><oc:name/><oc:size/><oc:permissions/><v:integrity-id/>\(checksums ? "<oc:checksums/>" : "")
      </d:prop></d:propfind>
      """
  }
}

private struct DrivePage: Decodable {
  let value: [Drive]
  let nextLink: String?
  enum CodingKeys: String, CodingKey {
    case value
    case nextLink = "@odata.nextLink"
  }
}

private struct Drive: Decodable {
  let id: String
  let name: String
  let contentType: String?
  let driveType: DriveTypeHint?
  let root: DriveRoot?
  let presentation: CloudSpacePresentation

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    id = try values.decode(String.self, forKey: .id)
    name = try values.decode(String.self, forKey: .name)
    contentType = try values.decodeIfPresent(String.self, forKey: .contentType)
    driveType = try values.decodeIfPresent(DriveTypeHint.self, forKey: .driveType)
    root = try values.decodeIfPresent(DriveRoot.self, forKey: .root)
    presentation = CloudSpacePresentation(from: decoder)
  }

  var isVault: Bool { contentType == "application/vnd.opencloud.vault" }
  enum CodingKeys: String, CodingKey {
    case id, name, root, driveType
    case contentType = "@libre.graph.contentType"
  }
}

// Unknown/malformed hints must not change ordinary listing or encrypted discovery admission.
private struct DriveTypeHint: Decodable {
  let isProject: Bool?
  let isPersonal: Bool?
  let isPersonalOrProject: Bool
  init(from decoder: any Decoder) throws {
    let value = try? decoder.singleValueContainer().decode(String.self)
    isPersonalOrProject = value == "personal" || value == "project"
    switch value {
    case "project", "personal", "virtual":
      isProject = value == "project"
      isPersonal = value == "personal"
    default:
      isProject = nil
      isPersonal = nil
    }
  }
}

private struct DriveRoot: Decodable {
  let id: String
  let webDavUrl: URL
  let deleted: DeletedState?
}

private struct DeletedState: Decodable { let state: String? }
