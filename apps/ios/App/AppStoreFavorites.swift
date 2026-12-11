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
        #if DEBUG
          if FavoritesLayoutUITestFixture.enabled(in: self, context: context) {
            self.favorites.publish(try FavoritesLayoutUITestFixture.listing(), provenance: .saved)
            return true
          }
        #endif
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
        guard !location.item.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
        self.favorites.markSaved()
        try await services.action(false, location.item, location.space, authorization) {
          try await self.requireFavorites(context, ticket: ticket)
        }
        try self.requireFavorites(context, ticket: ticket)
        try await self.refreshAfterFavoriteChange(
          context: context, ticket: ticket, services: services)
        return true
      })
  }

  func setFavorite(_ desired: Bool, item: CloudItem, context: AccountSearchContext) async {
    guard !item.isEncryptedBoundary, items.contains(item),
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
        try await services.action(desired, item, space, authorization) {
          try await self.requireFavoriteItem(item, in: space, context: context, ticket: ticket)
        }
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

  private func requireFavoriteItem(
    _ item: CloudItem, in space: CloudSpace, context: AccountSearchContext, ticket: UUID
  ) throws {
    try requireFavorites(context, ticket: ticket)
    guard selectedSpace == space, items.contains(item) else {
      throw AccountFavoritesError.unavailable
    }
  }

  /// One admitted foreground batch; no browser refresh or recursive Favorites.run call.
  func addFavorites(_ scope: OrdinaryFileFavoriteBatchScope) async
    -> OrdinaryFileFavoriteBatchResult
  {
    var result = OrdinaryFileFavoriteBatchResult(
      requested: scope.targets.count, acknowledged: 0, status: .cancelled)
    guard (try? scope.requireCurrent(in: self)) != nil else { return result }
    let context = scope.context
    _ = await favorites.run(
      context: context, phase: .changing,
      current: { (try? scope.requireCurrent(in: self)) != nil },
      operation: { ticket in
        try self.requireFavoriteBatch(scope, ticket: ticket)
        let observations = scope.observeCancellation(in: self, ticket: ticket)
        defer { for observation in observations { observation.cancel() } }
        let services: FavoritesServices
        do { services = try self.favoritesServices(context: context) } catch {
          result.status = (try? scope.requireCurrent(in: self)) == nil ? .cancelled : .stopped
          throw error
        }
        let execution = await OrdinaryFileFavoriteBatchRunner.run(
          count: scope.targets.count,
          requireCurrent: { try self.requireFavoriteBatch(scope, ticket: ticket) },
          perform: { index in
            let target = scope.targets[index]
            let authorization = try await services.authorization()
            try self.requireFavoriteBatch(scope, ticket: ticket)
            self.favorites.markSaved()
            try await services.action(true, target.item, target.space, authorization) {
              try await self.requireFavoriteBatch(scope, ticket: ticket)
            }
          },
          refresh: {
            try await self.refreshAfterFavoriteChange(
              context: context, ticket: ticket, services: services,
              requireCurrent: { try scope.requireCurrent(in: self) })
          })
        result = execution.result
        if let failure = execution.failure { throw failure }
        return result.status == .completed
      })
    return result
  }

  private func requireFavoriteBatch(_ scope: OrdinaryFileFavoriteBatchScope, ticket: UUID) throws {
    try scope.requireCurrent(in: self)
    try requireFavorites(scope.context, ticket: ticket)
  }

  private func refreshAfterFavoriteChange(
    context: AccountSearchContext, ticket: UUID, services: FavoritesServices,
    requireCurrent: @MainActor () throws -> Void = {}
  ) async throws {
    do {
      try await refreshFavorites(
        context: context, ticket: ticket, services: services, requireCurrent: requireCurrent)
    } catch is CancellationError { throw CancellationError() } catch {
      throw AccountFavoritesError.refreshAfterChange
    }
  }

  private func refreshFavorites(
    context: AccountSearchContext, ticket: UUID, services: FavoritesServices,
    requireCurrent: @MainActor () throws -> Void = {}
  ) async throws {
    try requireCurrent()
    try requireFavorites(context, ticket: ticket)
    let authorization = try await services.authorization()
    try requireCurrent()
    try requireFavorites(context, ticket: ticket)
    let snapshot = try await services.snapshot(authorization)
    try requireCurrent()
    try requireFavorites(context, ticket: ticket)
    let account = favoriteAccount(context)
    guard snapshot.accountID.utf8.elementsEqual(account.id.utf8),
      snapshot.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw CloudError.invalidResponse }
    let listing = try await services.disk.write(snapshot, account: account)
    try requireCurrent()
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
