import Foundation
import RaiunCore

struct ItemSharingContext: Identifiable {
  let id = UUID()
  let session: AccountSearchContext
  let item: CloudItem
  let space: CloudSpace
}

enum AccountSharingError: LocalizedError, Equatable {
  case unavailable, sampleAccount
  var errorDescription: String? {
    switch self {
    case .unavailable: "This account or item changed. Close Sharing and open it again."
    case .sampleAccount: "These are sample files. Sharing needs a connected server."
    }
  }
}

extension AppStore {
  func sharingContext(for item: CloudItem) -> ItemSharingContext? {
    guard !item.isEncryptedBoundary, items.contains(item), let space = selectedSpace,
      let session = searchContext()
    else { return nil }
    return ItemSharingContext(session: session, item: item, space: space)
  }

  func sharingContextIsCurrent(_ context: ItemSharingContext) -> Bool {
    searchContextIsCurrent(context.session) && selectedSpace == context.space
      && items.contains(context.item) && !context.item.isEncryptedBoundary
  }

  func inspectSharing(context: ItemSharingContext) async throws -> ItemSharingInspection {
    try Task.checkCancellation()
    guard sharingContextIsCurrent(context) else { throw AccountSharingError.unavailable }
    #if DEBUG
      // DEV-LIMIT(IOS-012): Real parsing over fixed synthetic in-memory responses.
      if isUITest && PublicLinksUITestFixture.enabled {
        let account = context.session.account
        let item = context.item
        let space = context.space
        let result = try await checkedSearchResult(context: context.session) {
          try await PublicLinksUITestFixture.inspect(account: account, item: item, space: space)
        }
        guard sharingContextIsCurrent(context) else { throw AccountSharingError.unavailable }
        return result
      }
    #endif
    guard !isUITest else { throw AccountSharingError.sampleAccount }
    let account = context.session.account
    let client = ItemSharingClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    let authorization = try await credential(account)
    try Task.checkCancellation()
    guard sharingContextIsCurrent(context) else { throw AccountSharingError.unavailable }
    let item = context.item
    let space = context.space
    let inspection = try await checkedSearchResult(context: context.session) {
      try await client.inspect(item, in: space, credential: authorization)
    }
    guard sharingContextIsCurrent(context),
      inspection.accountID.utf8.elementsEqual(account.id.utf8),
      inspection.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw AccountSharingError.unavailable }
    return inspection
  }
}
