import Foundation
import RaiunCore

private typealias PublicLinkOperation<Value: Sendable> =
  @Sendable (PublicLinksClient, CloudItem, CloudSpace, AccessCredential) async throws -> Value

extension AppStore {
  func createPublicLink(_ draft: PublicLinkDraft, context: ItemSharingContext) async throws
    -> PublicLinkAcknowledgement
  {
    try await publicLinkOperation(context: context) { client, item, space, credential in
      try await client.create(draft, for: item, in: space, credential: credential)
    }
  }

  func retrievePublicLink(shareID: String, context: ItemSharingContext) async throws
    -> TransientPublicLink
  {
    try await publicLinkOperation(context: context) { client, item, space, credential in
      try await client.retrieve(shareID: shareID, for: item, in: space, credential: credential)
    }
  }

  func revokePublicLink(shareID: String, context: ItemSharingContext) async throws
    -> PublicLinkAcknowledgement
  {
    try await publicLinkOperation(context: context) { client, item, space, credential in
      try await client.revoke(shareID: shareID, for: item, in: space, credential: credential)
    }
  }

  private func publicLinkOperation<Value: Sendable>(
    context: ItemSharingContext,
    operation: @escaping PublicLinkOperation<Value>
  ) async throws -> Value {
    try Task.checkCancellation()
    guard sharingContextIsCurrent(context) else { throw AccountSharingError.unavailable }
    let account = context.session.account
    let (client, authorization) = try await publicLinkConnection(account)
    try Task.checkCancellation()
    guard sharingContextIsCurrent(context) else { throw AccountSharingError.unavailable }
    let item = context.item
    let space = context.space
    let result = try await checkedSearchResult(context: context.session) {
      try await operation(client, item, space, authorization)
    }
    guard sharingContextIsCurrent(context) else { throw AccountSharingError.unavailable }
    return result
  }

  private func publicLinkConnection(_ account: SavedAccount) async throws
    -> (PublicLinksClient, AccessCredential)
  {
    #if DEBUG
      // DEV-LIMIT(IOS-012): Paired flags select a fixed in-memory protocol actor.
      if isUITest && PublicLinksUITestFixture.enabled {
        return (
          try PublicLinksUITestFixture.client(account: account), PublicLinksUITestFixture.credential
        )
      }
    #endif
    guard !isUITest else { throw AccountSharingError.sampleAccount }
    let client = PublicLinksClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    return (client, try await credential(account))
  }
}
