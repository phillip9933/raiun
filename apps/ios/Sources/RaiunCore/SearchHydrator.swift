import Foundation

public struct SearchBreadcrumb: Hashable, Sendable {
  public let name: String
  public let url: URL
  public let itemID: String
}

/// A verified normal browser location, not permission to act without the caller's
/// current account/generation checks. Breadcrumbs include root through parent only.
public struct SearchLocation: Sendable {
  public let accountID: String
  public let space: CloudSpace
  public let parentFolder: URL
  public let parentItems: [CloudItem]
  public let item: CloudItem
  public let breadcrumbs: [SearchBreadcrumb]

  #if DEBUG
    // DEV-LIMIT(IOS-011): Hosted and UI fixtures use a synthetic Space root.
    public static func fixtureAtSpaceRoot(
      accountID: String, space: CloudSpace, items: [CloudItem], selected item: CloudItem
    ) -> SearchLocation {
      SearchLocation(
        accountID: accountID, space: space, parentFolder: space.davRoot, parentItems: items,
        item: item,
        breadcrumbs: [
          SearchBreadcrumb(name: space.name, url: space.davRoot, itemID: space.rootItemID)
        ])
    }
  #endif
}

public enum SearchHydrationError: Error, Equatable, Sendable, LocalizedError {
  case invalidLocator, staleResource, requestLimit

  public var errorDescription: String? {
    switch self {
    case .invalidLocator:
      "This search result does not belong to an available account or Space. Search again."
    case .staleResource:
      "This search result changed or is no longer available at this location. Search again."
    case .requestLimit:
      "This location is too deep to check safely. Browse to it from its Space."
    }
  }
}

/// Resolves only the supplied path. It does not search for a moved resource,
/// follow redirects, alter browser state, preview files or perform mutations.
public struct SearchHydrator: Sendable {
  private let account: CloudAccount
  private let client: OpenCloudClient
  private static let maximumListings = 32

  public init(
    account: CloudAccount, transport: any HTTPTransport = URLSessionTransport(),
    networkPolicy: HTTPNetworkPolicy = .standard
  ) {
    self.account = account
    client = OpenCloudClient(account: account, transport: transport, networkPolicy: networkPolicy)
  }

  public func resolve(_ locator: SearchLocator, credential: AccessCredential) async throws
    -> SearchLocation
  {
    try await resolve(
      ownerID: locator.accountID, admittedSpace: locator.space, resourceID: locator.resourceID,
      url: locator.url, expectedFolder: locator.isFolder, credential: credential)
  }

  /// Resolve a local document reference without treating its stored metadata as authority.
  public func resolveOrdinaryFile(
    id: String, url: URL, in space: CloudSpace, credential: AccessCredential
  ) async throws -> SearchLocation {
    try await resolve(
      ownerID: account.id, admittedSpace: space, resourceID: id, url: url,
      expectedFolder: false, credential: credential)
  }

  /// Only a fresh ordinary listing can turn a gallery tile into an open request.
  public func resolveGalleryItem(
    _ item: CloudItem, in space: CloudSpace, folderID: String, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> SearchLocation {
    let reader = client.scoped(to: requireCurrent, requireExactResponseURL: true)
    let location = try await SearchHydrator(account: account, client: reader).resolve(
      ownerID: account.id, admittedSpace: space, resourceID: item.id, url: item.url,
      expectedFolder: false, credential: credential)
    guard location.space.isPersonal == true || location.space.isProject == true,
      location.breadcrumbs.last?.itemID.utf8.elementsEqual(folderID.utf8) == true,
      location.item.name.utf8.elementsEqual(item.name.utf8),
      location.item.size == item.size,
      let version = try? OpenCloudClient.strongETag(item.etag),
      try OpenCloudClient.strongETag(location.item.etag).utf8.elementsEqual(version.utf8)
    else { throw SearchHydrationError.staleResource }
    try await reader.verifyNewTextDraftFolder(
      location.parentFolder, expectedID: folderID, in: location.space, credential: credential)
    try await requireCurrent()
    return location
  }

  private init(account: CloudAccount, client: OpenCloudClient) {
    self.account = account
    self.client = client
  }

  /// Favorites supplies no kind. The authoritative parent listing determines it;
  /// all account, origin, ancestor, identity and path checks remain the same.
  public func resolve(_ locator: FavoriteLocator, credential: AccessCredential) async throws
    -> SearchLocation
  {
    try await resolve(
      ownerID: locator.accountID, admittedSpace: locator.space, resourceID: locator.resourceID,
      url: locator.url, expectedFolder: nil, credential: credential)
  }

  /// Recents retains a last-known path, without an authoritative Space snapshot.
  /// Discover its exact Space once; moved or replaced files are never substituted.
  public func resolve(_ locator: RecentFileLocator, credential: AccessCredential) async throws
    -> SearchLocation
  {
    try Task.checkCancellation()
    guard !account.id.isEmpty, locator.accountID.utf8.elementsEqual(account.id.utf8),
      locator.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      !locator.spaceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !locator.resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { throw SearchHydrationError.invalidLocator }
    let policy = try EndpointPolicy(server: account.server)
    try policy.sameOrigin(locator.url)
    try policy.refuseVault(locator.url)
    let discovered = try await client.listSpaces(credential: credential)
    try Task.checkCancellation()
    let matching = discovered.filter { $0.id.utf8.elementsEqual(locator.spaceID.utf8) }
    guard matching.count == 1, let space = matching.first else {
      throw SearchHydrationError.invalidLocator
    }
    return try await resolve(
      ownerID: locator.accountID, admittedSpace: space, resourceID: locator.resourceID,
      url: locator.url, expectedFolder: false, discoveredSpaces: discovered, credential: credential)
  }

  private func resolve(
    ownerID: String, admittedSpace: CloudSpace, resourceID: String, url: URL,
    expectedFolder: Bool?, discoveredSpaces: [CloudSpace]? = nil, credential: AccessCredential
  ) async throws -> SearchLocation {
    try Task.checkCancellation()
    guard ownerID.utf8.elementsEqual(account.id.utf8),
      !admittedSpace.id.isEmpty, !admittedSpace.rootItemID.isEmpty,
      !resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { throw SearchHydrationError.invalidLocator }
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(url, in: admittedSpace.davRoot, allowRoot: false)
    let relative = Array(
      url.cloudPathSegments.dropFirst(admittedSpace.davRoot.cloudPathSegments.count))
    // One depth-1 listing per ancestor, including the Space root. The existing
    // Graph discovery has its own separate pagination and response-size bounds.
    guard relative.count <= Self.maximumListings else { throw SearchHydrationError.requestLimit }

    let discovered: [CloudSpace]
    if let discoveredSpaces {
      discovered = discoveredSpaces
    } else {
      discovered = try await client.listSpaces(credential: credential)
    }
    try Task.checkCancellation()
    let matching = discovered.filter { $0.id.utf8.elementsEqual(admittedSpace.id.utf8) }
    guard matching.count == 1, let space = matching.first,
      space.rootItemID.utf8.elementsEqual(admittedSpace.rootItemID.utf8),
      Self.samePath(space.davRoot, admittedSpace.davRoot),
      discovered.filter({ Self.samePath($0.davRoot, space.davRoot) }).count == 1
    else { throw SearchHydrationError.invalidLocator }
    // Both old and discovered roots must be admitted on the same account origin.
    try policy.resource(url, in: space.davRoot, allowRoot: false)

    var parent = space.davRoot
    var breadcrumbs = [SearchBreadcrumb(name: space.name, url: parent, itemID: space.rootItemID)]
    var parentItems = try await client.children(in: space, folder: parent, credential: credential)
    try Task.checkCancellation()
    for component in relative.dropLast() {
      try Task.checkCancellation()
      let expected = try client.childURL(name: component, parent: parent, in: space)
      let folder = try Self.onlyItem(at: expected, in: parentItems)
      guard folder.isFolder else { throw SearchHydrationError.staleResource }
      guard !folder.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
      parent = folder.url
      breadcrumbs.append(SearchBreadcrumb(name: folder.name, url: parent, itemID: folder.id))
      parentItems = try await client.children(in: space, folder: parent, credential: credential)
      try Task.checkCancellation()
    }
    let item = try Self.onlyItem(at: url, in: parentItems)
    guard item.id.utf8.elementsEqual(resourceID.utf8) else {
      throw SearchHydrationError.staleResource
    }
    if let expectedFolder, item.isFolder != expectedFolder {
      throw SearchHydrationError.staleResource
    }
    guard !item.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
    try Task.checkCancellation()
    return SearchLocation(
      accountID: account.id, space: space, parentFolder: parent, parentItems: parentItems,
      item: item, breadcrumbs: breadcrumbs)
  }

  private static func onlyItem(at url: URL, in items: [CloudItem]) throws -> CloudItem {
    let matching = items.filter { samePath($0.url, url) }
    guard matching.count == 1, let item = matching.first else {
      throw SearchHydrationError.staleResource
    }
    return item
  }

  private static func samePath(_ lhs: URL, _ rhs: URL) -> Bool {
    let left = lhs.cloudPathSegments
    let right = rhs.cloudPathSegments
    return left.count == right.count
      && zip(left, right).allSatisfy { pair in
        pair.0.utf8.elementsEqual(pair.1.utf8)
      }
  }
}
