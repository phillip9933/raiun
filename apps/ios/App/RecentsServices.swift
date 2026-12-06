import Foundation
import RaiunCore

struct RecentsServices: Sendable {
  let disk: RecentsDisk
  let authorization: @MainActor @Sendable () async throws -> AccessCredential
  let resolve: @Sendable (RecentFileLocator, AccessCredential) async throws -> SearchLocation
}

extension AppStore {
  func recentsServices(account: SavedAccount) throws -> RecentsServices {
    try requireRecentsAccount(account)
    guard !isUITest else { throw AccountRecentsError.sampleAccount }
    #if DEBUG
      // DEV-LIMIT(IOS-011): No Release storage or hydration override.
      if let services = recents.testServices { return services }
    #endif
    let disk: RecentsDisk
    if let existing = recents.disk {
      disk = existing
    } else {
      disk = try RecentsDisk(root: FileLibraryDisk.root())
      recents.disk = disk
    }
    let cloud = CloudAccount(
      id: account.id, server: account.server, displayName: account.displayName)
    return RecentsServices(
      disk: disk, authorization: { try await self.credential(account) },
      resolve: { try await SearchHydrator(account: cloud).resolve($0, credential: $1) })
  }
}
