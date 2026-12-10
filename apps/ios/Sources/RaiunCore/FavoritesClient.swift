import Foundation

public enum FavoritesError: Error, Equatable, Sendable, LocalizedError {
  case unsupportedItem, itemChanged

  public var errorDescription: String? {
    switch self {
    case .unsupportedItem: "Favorites currently support ordinary files only."
    case .itemChanged: "This file changed. Refresh and try again."
    }
  }
}

/// Explicit desired-state actions for ordinary files only; no inventory or UI state.
/// Graph acknowledges the metadata action without an atomic If-Match guarantee.
/// A stopped or failed request may have changed the server; no application retry occurs.
public struct FavoritesClient: Sendable {
  private let account: CloudAccount
  private let metadataTransport: any HTTPTransport
  private let actionTransport: any HTTPTransport
  private static let initiatorID = UUID().uuidString

  public init(
    account: CloudAccount, metadataTransport: any HTTPTransport = URLSessionTransport(),
    actionTransport: (any HTTPTransport)? = nil
  ) {
    self.account = account
    self.metadataTransport = metadataTransport
    self.actionTransport = actionTransport ?? FavoriteActionTransport(server: account.server)
  }

  public func setFavorite(
    _ favorite: Bool, for item: CloudItem, in space: CloudSpace, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void = {}
  ) async throws {
    try Task.checkCancellation()
    try await requireCurrent()
    guard !account.id.isEmpty else { throw CloudError.invalidEndpoint }
    guard !item.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
    guard !item.isFolder else { throw FavoritesError.unsupportedItem }
    try EndpointPolicy(server: account.server).resource(
      item.url, in: space.davRoot, allowRoot: false)
    let expectedETag = try OpenCloudClient.strongETag(item.etag)
    let locator = SearchLocator(
      accountID: account.id, space: space, resourceID: item.id,
      url: item.url, name: item.name, isFolder: false)
    let location = try await SearchHydrator(account: account, transport: metadataTransport)
      .resolve(locator, credential: credential)
    try Task.checkCancellation()
    let currentETag = try OpenCloudClient.strongETag(location.item.etag)
    guard expectedETag.utf8.elementsEqual(currentETag.utf8) else {
      throw FavoritesError.itemChanged
    }
    let request = try FavoriteActionPolicy.request(
      server: account.server, resourceID: location.item.id, favorite: favorite,
      credential: credential, initiatorID: Self.initiatorID)
    try Task.checkCancellation()
    try await requireCurrent()
    try Task.checkCancellation()
    let response: HTTPResponse
    do {
      response = try await actionTransport.send(request, maximumResponseBytes: 64 * 1_024)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch let error as CloudError {
      throw error
    } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    guard response.body.count <= 64 * 1_024 else { throw CloudError.responseTooLarge }
    guard (200..<300).contains(response.status) else { throw CloudError.http(response.status) }
    try await requireCurrent()
    try Task.checkCancellation()
  }
}
