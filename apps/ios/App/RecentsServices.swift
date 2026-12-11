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
    #if DEBUG
      // DEV-LIMIT(IOS-011): No Release storage or hydration override.
      if let services = recents.testServices(for: account, sampleMode: isUITest) { return services }
    #endif
    guard !isUITest else { throw AccountRecentsError.sampleAccount }
    let disk: RecentsDisk
    if let existing = recents.disk {
      disk = existing
    } else {
      disk = try RecentsDisk(root: FileLibraryDisk.root())
      recents.disk = disk
    }
    let cloud = CloudAccount(
      id: account.id, server: account.server, displayName: account.displayName)
    let admission = try appLock.captureAdmission()
    return RecentsServices(
      disk: disk,
      authorization: {
        try self.appLock.require(admission)
        try self.requireRecentsAccount(account)
        return try await self.credential(account)
      },
      resolve: { locator, credential in
        try await self.resolveRecent(
          locator, credential: credential, cloud: cloud, account: account, admission: admission)
      })
  }

  private func resolveRecent(
    _ locator: RecentFileLocator, credential: AccessCredential, cloud: CloudAccount,
    account: SavedAccount, admission: AppLockController.Admission
  ) async throws -> SearchLocation {
    try appLock.require(admission)
    try requireRecentsAccount(account)
    let result = try await network {
      try await SearchHydrator(account: cloud).resolve(locator, credential: credential)
    }
    try appLock.require(admission)
    try requireRecentsAccount(account)
    return result
  }
}
