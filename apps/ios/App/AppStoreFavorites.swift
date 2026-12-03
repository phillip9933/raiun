import Foundation
import RaiunCore

extension AppStore {
  func requireFavorites(_ context: AccountSearchContext, ticket: UUID? = nil) throws {
    try Task.checkCancellation()
    guard searchContextIsCurrent(context),
      ticket.map({ favorites.isCurrent($0, context: context) }) ?? true
    else { throw AccountFavoritesError.unavailable }
  }

  func loadFavorites(context: AccountSearchContext, savedFirst: Bool = true) async {
    guard searchContextIsCurrent(context) else { return }
    _ = await favorites.run(
      context: context, phase: savedFirst ? .loading : .refreshing,
      current: { self.searchContextIsCurrent(context) },
      operation: { ticket in
        try self.requireFavorites(context, ticket: ticket)
        let services = try self.favoritesServices(context: context)
        let account = self.favoriteAccount(context)
        if savedFirst {
          do {
            let saved = try await services.disk.read(account: account)
            try self.requireFavorites(context, ticket: ticket)
            if let saved { self.favorites.publish(saved, provenance: .saved) }
          } catch is CancellationError { throw CancellationError() } catch {
            try self.requireFavorites(context, ticket: ticket)
            // A failed cache read must not prevent an authenticated refresh.
          }
        }
        try await self.refreshFavorites(context: context, ticket: ticket, services: services)
        return true
      })
  }

  func showFavorite(_ locator: FavoriteLocator, context: AccountSearchContext) async -> Bool {
    guard searchContextIsCurrent(context), favorites.contains(locator) else { return false }
    return await favorites.run(
      context: context, phase: .locating,
      current: { self.searchContextIsCurrent(context) },
      operation: { ticket in
        let services = try self.favoritesServices(context: context)
        let authorization = try await services.authorization()
        try self.requireFavorites(context, ticket: ticket)
        let location = try await services.resolve(locator, authorization)
        try self.requireFavorites(context, ticket: ticket)
        try self.installSearchLocation(location, context: context, preservingFavoritesWork: true)
        return true
      })
  }

  func removeFavorite(_ locator: FavoriteLocator, context: AccountSearchContext) async {
    guard searchContextIsCurrent(context), favorites.contains(locator),
      locator.accountID.utf8.elementsEqual(context.account.id.utf8)
    else { return }
    _ = await favorites.run(
      context: context, phase: .changing,
      current: { self.searchContextIsCurrent(context) },
      operation: { ticket in
        let services = try self.favoritesServices(context: context)
        let authorization = try await services.authorization()
        try self.requireFavorites(context, ticket: ticket)
        let location = try await services.resolve(locator, authorization)
        try self.requireFavorites(context, ticket: ticket)
        guard location.accountID.utf8.elementsEqual(context.account.id.utf8) else {
          throw CloudError.invalidResponse
        }
        guard !location.item.isFolder else { throw FavoritesError.unsupportedItem }
        guard !location.item.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
        self.favorites.markSaved()
        try await services.action(false, location.item, location.space, authorization)
        try self.requireFavorites(context, ticket: ticket)
        try await self.refreshAfterFavoriteChange(
          context: context, ticket: ticket, services: services)
        return true
      })
  }

  func setFavorite(_ desired: Bool, item: CloudItem, context: AccountSearchContext) async {
    guard !item.isFolder, !item.isEncryptedBoundary, items.contains(item),
      let space = selectedSpace, searchContextIsCurrent(context)
    else { return }
    let succeeded = await favorites.run(
      context: context, phase: .changing,
      current: { self.searchContextIsCurrent(context) },
      operation: { ticket in
        let services = try self.favoritesServices(context: context)
        let authorization = try await services.authorization()
        try self.requireFavorites(context, ticket: ticket)
        guard self.selectedSpace == space, self.items.contains(item) else {
          throw AccountFavoritesError.unavailable
        }
        self.favorites.markSaved()
        try await services.action(desired, item, space, authorization)
        try self.requireFavorites(context, ticket: ticket)
        try await self.refreshAfterFavoriteChange(
          context: context, ticket: ticket, services: services)
        return true
      })
    if searchContextIsCurrent(context) {
      if let failure = favorites.failure {
        message = failure
      } else if succeeded {
        message = desired ? "Added to Favorites." : "Removed from Favorites."
      }
    }
  }

  private func refreshAfterFavoriteChange(
    context: AccountSearchContext, ticket: UUID, services: FavoritesServices
  ) async throws {
    do {
      try await refreshFavorites(context: context, ticket: ticket, services: services)
    } catch is CancellationError { throw CancellationError() } catch {
      throw AccountFavoritesError.refreshAfterChange
    }
  }

  private func refreshFavorites(
    context: AccountSearchContext, ticket: UUID, services: FavoritesServices
  ) async throws {
    try requireFavorites(context, ticket: ticket)
    let authorization = try await services.authorization()
    try requireFavorites(context, ticket: ticket)
    let snapshot = try await services.snapshot(authorization)
    try requireFavorites(context, ticket: ticket)
    let account = favoriteAccount(context)
    guard snapshot.accountID.utf8.elementsEqual(account.id.utf8),
      snapshot.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw CloudError.invalidResponse }
    let listing = try await services.disk.write(snapshot, account: account)
    try requireFavorites(context, ticket: ticket)
    favorites.publish(listing, provenance: .checked)
  }

  /// The journal must persist removal intent before any permanent disk tombstone.
  func drainFavorites() async {
    await favorites.drain()
  }

  private func favoriteAccount(_ context: AccountSearchContext) -> CloudAccount {
    CloudAccount(
      id: context.account.id, server: context.account.server,
      displayName: context.account.displayName)
  }
}
