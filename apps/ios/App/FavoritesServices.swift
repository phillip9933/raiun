import Foundation
import RaiunCore

/// The normal effect boundary is constructed only after account/context admission.
struct FavoritesServices: Sendable {
  let disk: FavoritesDisk
  let authorization: @MainActor @Sendable () async throws -> AccessCredential
  let snapshot: @Sendable (AccessCredential) async throws -> FavoriteSnapshot
  let resolve: @Sendable (FavoriteLocator, AccessCredential) async throws -> SearchLocation
  let action:
    @Sendable (
      Bool, CloudItem, CloudSpace, AccessCredential, @escaping @Sendable () async throws -> Void
    ) async throws -> Void
}

extension AppStore {
  func favoritesServices(context: AccountSearchContext) throws -> FavoritesServices {
    try requireFavorites(context)
    guard !isUITest else { throw AccountFavoritesError.sampleAccount }
    #if DEBUG
      // DEV-LIMIT(IOS-010): No Release override or fallback from synthetic services.
      if let services = favorites.testServices { return services }
    #endif
    let disk: FavoritesDisk
    if let existing = favorites.disk {
      disk = existing
    } else {
      disk = try FavoritesDisk(root: FileLibraryDisk.root())
      favorites.disk = disk
    }
    let account = CloudAccount(
      id: context.account.id, server: context.account.server,
      displayName: context.account.displayName)
    let savedAccount = context.account
    return FavoritesServices(
      disk: disk,
      authorization: {
        try self.requireFavorites(context)
        return try await self.credential(savedAccount)
      },
      snapshot: { credential in
        try await self.checkedSearchResult(context: context) {
          try await FavoriteInventoryClient(account: account).snapshot(credential: credential)
        }
      },
      resolve: { locator, credential in
        try await self.checkedSearchResult(context: context) {
          try await SearchHydrator(account: account).resolve(locator, credential: credential)
        }
      },
      action: { desired, item, space, credential, requireCurrent in
        try await self.checkedSearchResult(context: context) {
          try await FavoritesClient(account: account).setFavorite(
            desired, for: item, in: space, credential: credential, requireCurrent: requireCurrent)
        }
      })
  }
}
