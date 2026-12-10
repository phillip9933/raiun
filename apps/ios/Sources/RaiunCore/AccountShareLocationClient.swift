import Foundation

extension ItemSharingClient {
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
    let page = try await SearchClient(account: account, transport: scoped).search(
      pattern: pattern, credential: credential)
    try await requireCurrent()
    guard page.accountID.utf8.elementsEqual(account.id.utf8),
      page.pattern.utf8.elementsEqual(pattern.utf8), !page.isCapped
    else { throw ItemSharingError.inventoryRowUnavailable }
    let matches = page.locators.filter {
      Data($0.resourceID.utf8).elementsEqual(identity.resourceID)
    }
    guard matches.count == 1, let locator = matches.first,
      locator.accountID.utf8.elementsEqual(identity.accountID),
      locator.isFolder == identity.isFolder
    else { throw ItemSharingError.inventoryRowUnavailable }

    try Task.checkCancellation()
    try await requireCurrent()
    let location = try await SearchHydrator(account: account, transport: scoped).resolve(
      locator, credential: credential)
    try await requireCurrent()
    guard location.accountID.utf8.elementsEqual(identity.accountID),
      Data(location.item.id.utf8).elementsEqual(identity.resourceID),
      location.item.isFolder == identity.isFolder,
      location.item.isEncryptedBoundary == false,
      location.space.id.utf8.elementsEqual(locator.space.id.utf8)
    else { throw ItemSharingError.inventoryRowUnavailable }
    try Task.checkCancellation()
    return location
  }

  private static func sameInventoryValue(_ lhs: String?, _ rhs: String?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): true
    case (let lhs?, let rhs?): lhs.utf8.elementsEqual(rhs.utf8)
    default: false
    }
  }

}
