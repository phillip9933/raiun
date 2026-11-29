import Foundation

public struct SearchBreadcrumb: Hashable, Sendable {
  public let name: String
  public let url: URL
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

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    client = OpenCloudClient(account: account, transport: transport)
  }

  public func resolve(_ locator: SearchLocator, credential: AccessCredential) async throws
    -> SearchLocation
  {
    try Task.checkCancellation()
    guard locator.accountID.utf8.elementsEqual(account.id.utf8),
      !locator.space.id.isEmpty, !locator.space.rootItemID.isEmpty,
      !locator.resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { throw SearchHydrationError.invalidLocator }
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(locator.url, in: locator.space.davRoot, allowRoot: false)
    let relative = Array(
      locator.url.cloudPathSegments.dropFirst(locator.space.davRoot.cloudPathSegments.count))
    // One depth-1 listing per ancestor, including the Space root. The existing
    // Graph discovery has its own separate pagination and response-size bounds.
    guard relative.count <= Self.maximumListings else { throw SearchHydrationError.requestLimit }

    let discovered = try await client.listSpaces(credential: credential)
    try Task.checkCancellation()
    let matching = discovered.filter { $0.id.utf8.elementsEqual(locator.space.id.utf8) }
    guard matching.count == 1, let space = matching.first,
      space.rootItemID.utf8.elementsEqual(locator.space.rootItemID.utf8),
      Self.samePath(space.davRoot, locator.space.davRoot),
      discovered.filter({ Self.samePath($0.davRoot, space.davRoot) }).count == 1
    else { throw SearchHydrationError.invalidLocator }
    // Both old and discovered roots must be admitted on the same account origin.
    try policy.resource(locator.url, in: space.davRoot, allowRoot: false)

    var parent = space.davRoot
    var breadcrumbs = [SearchBreadcrumb(name: space.name, url: parent)]
    var parentItems = try await client.children(in: space, folder: parent, credential: credential)
    try Task.checkCancellation()
    for component in relative.dropLast() {
      try Task.checkCancellation()
      let expected = try client.childURL(name: component, parent: parent, in: space)
      let folder = try Self.onlyItem(at: expected, in: parentItems)
      guard folder.isFolder else { throw SearchHydrationError.staleResource }
      guard !folder.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
      parent = folder.url
      breadcrumbs.append(SearchBreadcrumb(name: folder.name, url: parent))
      parentItems = try await client.children(in: space, folder: parent, credential: credential)
      try Task.checkCancellation()
    }
    let item = try Self.onlyItem(at: locator.url, in: parentItems)
    guard item.id.utf8.elementsEqual(locator.resourceID.utf8), item.isFolder == locator.isFolder
    else {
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
