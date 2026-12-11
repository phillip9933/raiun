import Foundation

extension ItemSharingClient {
  /// Retrieves a public link only after locating the exact ordinary resource
  /// from the reviewed outgoing-share snapshot. The URL remains transient.
  public func retrievePublicLinkResource(
    _ reviewed: AccountShareInventoryDetails, in inventory: AccountShareInventory,
    credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void = {}
  ) async throws -> TransientPublicLink {
    guard reviewed.canLocatePublicLinkResource,
      let identity = reviewed.grantIdentity,
      identity.kind == .publicLink,
      let shareID = String(data: identity.shareID, encoding: .utf8),
      (try? PublicLinkPolicy.encodedID(shareID)) != nil
    else { throw ItemSharingError.inventoryRowUnavailable }

    let location = try await locatePublicLinkResource(
      reviewed, in: inventory, credential: credential, requireCurrent: requireCurrent)
    try Task.checkCancellation()
    try await requireCurrent()
    guard Data(location.item.id.utf8) == identity.resourceID,
      location.item.isFolder == identity.isFolder,
      !location.item.isEncryptedBoundary
    else { throw ItemSharingError.inventoryRowUnavailable }

    let scoped = ScopedReadTransport(base: transport, requireCurrent: requireCurrent)
    let link = try await PublicLinksClient(
      account: account, metadataTransport: scoped, actionTransport: scoped
    ).retrieve(shareID: shareID, for: location.item, in: location.space, credential: credential)
    try Task.checkCancellation()
    try await requireCurrent()
    return link
  }

  /// Resolves one reviewed public-link resource without changing browser state.
  /// The OCS path is used only as a bounded search-name seed; identity comes
  /// from the exact OCS resource ID and the canonical DAV parent listing.
  public func locatePublicLinkResource(
    _ reviewed: AccountShareInventoryDetails, in inventory: AccountShareInventory,
    credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void = {}
  ) async throws -> SearchLocation {
    guard let pattern = reviewed.publicLinkLocatePattern,
      let identity = reviewed.grantIdentity,
      Data(account.id.utf8) == identity.accountID,
      Data(account.server.absoluteString.utf8) == identity.server,
      Data(inventory.accountID.utf8) == identity.accountID,
      Data(inventory.server.absoluteString.utf8) == identity.server,
      inventory.rows.filter({
        $0.exactIdentity == identity && $0.wireShareID == identity.shareID
      }).count == 1,
      let shareID = String(data: identity.shareID, encoding: .utf8),
      (try? PublicLinkPolicy.encodedID(shareID)) != nil
    else { throw ItemSharingError.inventoryRowUnavailable }

    try Task.checkCancellation()
    try await requireCurrent()
    let scoped = ScopedReadTransport(base: transport, requireCurrent: requireCurrent)
    let currentInventory = try await ItemSharingClient(account: account, transport: scoped)
      .accountInventory(credential: credential, requireCurrent: requireCurrent)
    try await requireCurrent()
    guard Data(currentInventory.accountID.utf8) == identity.accountID,
      Data(currentInventory.server.absoluteString.utf8) == identity.server
    else { throw ItemSharingError.inventoryRowUnavailable }
    let currentMatches = currentInventory.rows.filter { $0.exactIdentity == identity }
    guard currentMatches.count == 1, let current = currentMatches.first,
      current.kind == .publicLink,
      Self.sameInventoryValue(current.path, reviewed.row.path),
      Self.sameInventoryValue(current.label, reviewed.row.label),
      Self.sameInventoryValue(current.expiration, reviewed.row.expiration),
      current.verifiedPermissions == reviewed.permissions
    else { throw ItemSharingError.inventoryRowUnavailable }

    try Task.checkCancellation()
    try await requireCurrent()
    return try await locateExactOrdinaryResource(
      identity: identity, pattern: pattern, credential: credential,
      transport: scoped, requireCurrent: requireCurrent)
  }

  /// Locates one reviewed direct user/group grant without changing server state.
  /// The OCS path is only a bounded search seed; exact identity and ordinary
  /// file/folder proof come from the account inventory, search locator and DAV.
  public func locateAccountShareResource(
    _ reviewed: AccountShareInventoryDetails, in inventory: AccountShareInventory,
    credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void = {}
  ) async throws -> SearchLocation {
    guard let pattern = reviewed.ordinaryShareLocatePattern,
      let identity = reviewed.grantIdentity,
      Data(account.id.utf8) == identity.accountID,
      Data(account.server.absoluteString.utf8) == identity.server,
      Data(inventory.accountID.utf8) == identity.accountID,
      Data(inventory.server.absoluteString.utf8) == identity.server,
      inventory.rows.filter({
        $0.id == reviewed.row.id && $0.wireShareID == identity.shareID
          && $0.exactIdentity == identity
      }).count == 1
    else { throw ItemSharingError.inventoryRowUnavailable }

    try Task.checkCancellation()
    try await requireCurrent()
    let scoped = ScopedReadTransport(base: transport, requireCurrent: requireCurrent)
    let currentInventory = try await ItemSharingClient(account: account, transport: scoped)
      .accountInventory(credential: credential, requireCurrent: requireCurrent)
    try await requireCurrent()
    guard Data(currentInventory.accountID.utf8) == identity.accountID,
      Data(currentInventory.server.absoluteString.utf8) == identity.server
    else { throw ItemSharingError.inventoryRowUnavailable }
    let currentMatches = currentInventory.rows.filter { $0.exactIdentity == identity }
    guard currentMatches.count == 1, let current = currentMatches.first,
      current.kind == reviewed.row.kind,
      Self.sameInventoryValue(current.path, reviewed.row.path),
      Self.sameInventoryValue(current.recipientName, reviewed.row.recipientName),
      Self.sameInventoryValue(current.label, reviewed.row.label),
      Self.sameInventoryValue(current.expiration, reviewed.row.expiration),
      current.verifiedPermissions == reviewed.permissions
    else { throw ItemSharingError.inventoryRowUnavailable }

    return try await locateExactOrdinaryResource(
      identity: identity, pattern: pattern, credential: credential,
      transport: scoped, requireCurrent: requireCurrent)
  }

  private func locateExactOrdinaryResource(
    identity: AccountShareInventoryIdentity, pattern: String,
    credential: AccessCredential, transport: any HTTPTransport,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> SearchLocation {
    guard let identityAccountID = String(data: identity.accountID, encoding: .utf8) else {
      throw ItemSharingError.inventoryRowUnavailable
    }
    try Task.checkCancellation()
    try await requireCurrent()
    let page = try await SearchClient(account: account, transport: transport).search(
      pattern: pattern, credential: credential)
    try await requireCurrent()
    guard page.accountID.utf8.elementsEqual(identityAccountID.utf8),
      page.pattern.utf8.elementsEqual(pattern.utf8), !page.isCapped
    else { throw ItemSharingError.inventoryRowUnavailable }
    let matches = page.locators.filter {
      Data($0.resourceID.utf8).elementsEqual(identity.resourceID)
    }
    guard matches.count == 1, let locator = matches.first,
      locator.accountID.utf8.elementsEqual(identityAccountID.utf8),
      locator.isFolder == identity.isFolder
    else { throw ItemSharingError.inventoryRowUnavailable }

    try Task.checkCancellation()
    try await requireCurrent()
    let location = try await SearchHydrator(account: account, transport: transport).resolve(
      locator, credential: credential)
    try await requireCurrent()
    guard location.accountID.utf8.elementsEqual(identityAccountID.utf8),
      Data(location.item.id.utf8).elementsEqual(identity.resourceID),
      location.item.isFolder == identity.isFolder,
      location.item.isEncryptedBoundary == false,
      location.space.id.utf8.elementsEqual(locator.space.id.utf8)
    else { throw ItemSharingError.inventoryRowUnavailable }
    try Task.checkCancellation()
    return location
  }

  /// Revokes one reviewed public link only after locating its exact ordinary
  /// resource, then confirms the acknowledged share ID is absent from a fresh
  /// complete account inventory.
  public func revokePublicLinkResource(
    _ reviewed: AccountShareInventoryDetails, in inventory: AccountShareInventory,
    credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void = {}
  ) async throws -> AccountShareInventory {
    guard reviewed.canRevokePublicLink, let identity = reviewed.grantIdentity,
      let shareID = String(data: identity.shareID, encoding: .utf8)
    else { throw ItemSharingError.inventoryRowUnavailable }

    let scoped = ScopedReadTransport(base: transport, requireCurrent: requireCurrent)
    let location = try await ItemSharingClient(account: account, transport: scoped)
      .locatePublicLinkResource(
        reviewed, in: inventory, credential: credential, requireCurrent: requireCurrent)
    try Task.checkCancellation()
    try await requireCurrent()
    guard Data(location.item.id.utf8) == identity.resourceID,
      location.item.isFolder == identity.isFolder,
      !location.item.isEncryptedBoundary
    else { throw ItemSharingError.inventoryRowUnavailable }

    let actionBase = actionTransport ?? PublicLinkActionTransport(server: account.server)
    let scopedAction = ScopedReadTransport(base: actionBase, requireCurrent: requireCurrent)
    let acknowledgement = try await PublicLinksClient(
      account: account, metadataTransport: scoped, actionTransport: scopedAction
    ).revoke(shareID: shareID, for: location.item, in: location.space, credential: credential)
    try Task.checkCancellation()
    try await requireCurrent()
    guard Data(acknowledgement.shareID.utf8) == identity.shareID else {
      throw PublicLinkError.outcomeUncertain
    }

    let refreshed: AccountShareInventory
    do {
      refreshed = try await ItemSharingClient(account: account, transport: scoped)
        .accountInventory(credential: credential, requireCurrent: requireCurrent)
      try await requireCurrent()
    } catch {
      throw PublicLinkError.outcomeUncertain
    }
    guard Data(refreshed.accountID.utf8) == identity.accountID,
      Data(refreshed.server.absoluteString.utf8) == identity.server,
      !refreshed.rows.contains(where: { $0.wireShareID == identity.shareID })
    else { throw PublicLinkError.outcomeUncertain }
    return refreshed
  }

  private static func sameInventoryValue(_ lhs: String?, _ rhs: String?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): true
    case (let lhs?, let rhs?): lhs.utf8.elementsEqual(rhs.utf8)
    default: false
    }
  }

}
