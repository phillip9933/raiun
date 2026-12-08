import Foundation
import RaiunCore

extension AppStore {
  /// Call only from an explicit save action for a row in the ordinary browser.
  func saveFolderShortcut(_ folder: CloudItem) throws -> UUID {
    let permit = try appLock.captureAdmission()
    let context = try folderShortcutContext()
    let matches = items.filter {
      $0.id.utf8.elementsEqual(folder.id.utf8)
        && $0.url.absoluteString.utf8.elementsEqual(folder.url.absoluteString.utf8)
    }
    guard let space = selectedSpace, matches.count == 1, let selected = matches.first else {
      throw FolderShortcutError.unavailable
    }
    let account = folderShortcutAccount(context)
    let record = try SavedFolderShortcut(account: account, space: space, folder: selected)
    try appLock.require(permit)
    try FolderShortcutStore().save(record, account: account)
    return record.id
  }

  func savedFolders(context: AccountSearchContext) throws -> [SavedFolderShortcut] {
    try requireSavedFolders(context)
    return try FolderShortcutStore().all(account: folderShortcutAccount(context))
  }

  func removeSavedFolder(_ id: UUID, context: AccountSearchContext) throws -> [SavedFolderShortcut]
  {
    try requireSavedFolders(context)
    return try FolderShortcutStore().remove(id: id, account: folderShortcutAccount(context))
  }

  /// An in-app caller may consume the verified location synchronously. The
  /// authorization, location and errors belong inside the admitted app scene.
  func withSavedFolderShortcut(
    _ id: UUID, context: AccountSearchContext,
    use: @MainActor (SearchLocation, [CloudItem]) throws -> Void
  ) async throws {
    let permit = try appLock.captureAdmission()
    guard !isUITest, searchContextIsCurrent(context), !loading else {
      throw FolderShortcutError.unavailable
    }
    let account = folderShortcutAccount(context)
    let records = FolderShortcutStore()
    let record = try records.read(id: id, account: account)
    let authorization = try await credential(context.account)
    try appLock.require(permit)
    _ = try records.read(id: id, account: account)
    let (location, children) = try await checkedSearchResult(context: context) {
      let location = try await record.resolve(account: account, credential: authorization)
      let children = try await OpenCloudClient(account: account).verifiedFolderChildren(
        at: location.item.url, expectedID: location.item.id, in: location.space,
        credential: authorization)
      return (location, children)
    }
    try appLock.require(permit)
    guard searchContextIsCurrent(context), !loading else { throw FolderShortcutError.unavailable }
    // The saved shortcut can be replaced or removed while the network checks suspend.
    _ = try records.read(id: id, account: account)
    try use(location, children)
  }

  private func requireSavedFolders(_ context: AccountSearchContext) throws {
    try Task.checkCancellation()
    _ = try appLock.captureAdmission()
    guard !isUITest, searchContextIsCurrent(context), !loading else {
      throw FolderShortcutError.unavailable
    }
  }

  private func folderShortcutContext() throws -> AccountSearchContext {
    try Task.checkCancellation()
    guard !isUITest, let context = searchContext() else { throw FolderShortcutError.unavailable }
    return context
  }

  private func folderShortcutAccount(_ context: AccountSearchContext) -> CloudAccount {
    CloudAccount(
      id: context.account.id, server: context.account.server,
      displayName: context.account.displayName)
  }
}
