import Foundation

/// Named internal users on one authenticated folder vault root. The
/// ordinary sharing entry points still refuse encrypted resources.
public struct EncryptedFolderSharingClient: Sendable {
  private let account: CloudAccount
  private let metadata: any HTTPTransport
  private let action: any HTTPTransport
  private let locator: EncryptedFolderLocator
  private let verifiedProof: Data

  public init(
    account: CloudAccount, locator: EncryptedFolderLocator, verifiedProof: Data,
    metadataTransport: any HTTPTransport = URLSessionTransport(),
    actionTransport: (any HTTPTransport)? = nil
  ) {
    self.account = account
    self.locator = locator
    self.verifiedProof = verifiedProof
    metadata = metadataTransport
    action = actionTransport ?? InternalShareActionTransport(server: account.server)
  }

  public func list(
    credential: AccessCredential, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> [ItemShareRow] {
    try await freshRows(credential, requireCurrent).filter(isOrdinaryDirectGrant)
  }

  private func freshRows(
    _ credential: AccessCredential, _ requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> [ItemShareRow] {
    let client = itemClient(requireCurrent)
    try await requireRoot(credential, requireCurrent)
    let capabilities = try await client.capabilities(credential: credential)
    guard capabilities.sharingEnabled else { throw ItemSharingError.unsupported }
    let rows = try await client.itemRows(
      resourceID: locator.targetID, credential: credential, requireMatchingSources: true)
    try await requireRoot(credential, requireCurrent)
    return rows
  }

  public func search(
    query: String, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> RecipientSearchPage {
    let normalized = try RecipientSearchClient.normalizedQuery(query)
    try await requireRoot(credential, requireCurrent)
    let capabilities = try await itemClient(requireCurrent).capabilities(credential: credential)
    guard capabilities.sharingEnabled else { throw ItemSharingError.unsupported }
    let context = RecipientSearchContext(
      id: UUID(), accountID: account.id, server: account.server, query: normalized,
      space: locator.space, resourceID: locator.targetID, itemURL: locator.target, isFolder: true)
    let scoped = ScopedReadTransport(
      base: metadata, requireCurrent: requireCurrent, requireExactResponseURL: true)
    let page = try await RecipientSearchClient(account: account, transport: scoped).searchDirectory(
      context: context, credential: credential, membersOnly: true)
    try await requireRoot(credential, requireCurrent)
    return page
  }

  /// The view/download mask excludes edits, uploads, deletes and reshare.
  public func grant(
    _ recipient: ShareRecipient, from page: RecipientSearchPage, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> [ItemShareRow] {
    try InternalSharePolicy.recipient(
      recipient, context: page.context, account: account, item: item, space: locator.space)
    guard recipient.kind == .user,
      page.recipients.contains(where: { $0.key == recipient.key })
    else { throw InternalShareError.invalidRecipient }

    let current = try await list(credential: credential, requireCurrent: requireCurrent)
    guard
      !current.contains(where: { $0.recipientID?.utf8.elementsEqual(recipient.id.utf8) == true })
    else { throw InternalShareError.unverifiedShare }
    let refreshed = try await search(
      query: page.context.query, credential: credential, requireCurrent: requireCurrent)
    guard
      refreshed.recipients.contains(where: {
        $0.key == recipient.key && $0.label.utf8.elementsEqual(recipient.label.utf8)
      })
    else { throw InternalShareError.invalidRecipient }

    let fields = [
      "space": locator.targetID, "shareType": "0", "shareWith": recipient.id, "permissions": "1",
    ]
    let request = try InternalShareActionPolicy.request(
      server: account.server, fields: fields, credential: credential)
    try await requireRoot(credential, requireCurrent)
    do {
      let response = try await action.send(
        request, maximumResponseBytes: InternalShareResponseParser.maximumBytes)
      let receipt = try InternalShareResponseParser.created(
        response, item: item, recipient: recipient, permissions: 1, requireOrdinaryUser: true)
      let updated = try await list(credential: credential, requireCurrent: requireCurrent)
      let confirmed = updated.filter {
        $0.id.utf8.elementsEqual(receipt.shareID.utf8)
          && $0.recipientID?.utf8.elementsEqual(recipient.id.utf8) == true
          && $0.permissions == .recognizedBits(1)
      }
      guard confirmed.count == 1 else { throw InternalShareError.outcomeUncertain }
      return updated
    } catch { throw InternalShareError.outcomeUncertain }
  }

  public func revoke(
    _ reviewed: ItemShareRow, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> [ItemShareRow] {
    guard isOrdinaryDirectGrant(reviewed) else { throw InternalShareError.unverifiedShare }
    let current = try await list(credential: credential, requireCurrent: requireCurrent)
    let matches = current.filter { InternalSharePolicy.sameGrant(reviewed, $0) }
    guard matches.count == 1, let grant = matches.first,
      reviewed.expiration?.utf8.elementsEqual(grant.expiration?.utf8 ?? "".utf8) == true
        || (reviewed.expiration == nil && grant.expiration == nil)
    else { throw InternalShareError.unverifiedShare }
    try await requireRoot(credential, requireCurrent)
    let client = InternalSharesClient(
      account: account, metadataTransport: metadata, actionTransport: action)
    do {
      _ = try await client.revokeAccountInventoryGrant(
        grant, resourceID: locator.targetID, credential: credential, requireCurrent: requireCurrent)
      // A changed classification does not prove that the server removed a grant.
      let remaining = try await freshRows(credential, requireCurrent)
      guard !remaining.contains(where: { $0.id.utf8.elementsEqual(grant.id.utf8) }) else {
        throw InternalShareError.outcomeUncertain
      }
      return remaining.filter(isOrdinaryDirectGrant)
    } catch { throw InternalShareError.outcomeUncertain }
  }

  private var item: CloudItem {
    CloudItem(
      id: locator.targetID, name: locator.target.lastPathComponent, url: locator.target,
      isFolder: true, size: nil, modifiedAt: nil, etag: nil, isEncryptedBoundary: true)
  }

  private func itemClient(_ current: @escaping @Sendable () async throws -> Void)
    -> ItemSharingClient
  {
    ItemSharingClient(
      account: account,
      transport: ScopedReadTransport(
        base: metadata, requireCurrent: current, requireExactResponseURL: true))
  }

  private func isOrdinaryDirectGrant(_ row: ItemShareRow) -> Bool {
    guard row.kind == .user, row.hasOrdinaryRecipient else { return false }
    return (try? InternalSharePolicy.managed(row, item: item)) != nil
  }

  private func requireRoot(
    _ credential: AccessCredential, _ requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    try await requireCurrent()
    try Task.checkCancellation()
    guard locator.target.lastPathComponent.lowercased().hasSuffix(".vault"),
      EncryptedRootCreationClient.directoryID(locator.targetID, belongsTo: locator.space.id),
      !locator.targetID.utf8.elementsEqual(locator.parentID.utf8),
      !locator.targetID.utf8.elementsEqual(locator.space.rootItemID.utf8)
    else { throw EncryptedSpaceProofError.staleLocator }
    let scoped = ScopedReadTransport(
      base: metadata, requireCurrent: requireCurrent, requireExactResponseURL: true)
    let fresh = try await EncryptedFolderRootProofClient(account: account, transport: scoped)
      .fetch(for: locator, credential: credential)
    try await requireCurrent()
    try Task.checkCancellation()
    guard fresh.opaqueProof == verifiedProof else { throw EncryptedSpaceProofError.staleLocator }
  }
}
