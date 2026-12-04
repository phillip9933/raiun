import Combine
import Foundation
import RaiunCore

struct GuestPermissionsContext {
  let sharing: ItemSharingContext
  let folder: URL

  func accepts(_ listing: GuestPermissionsListing) -> Bool {
    Self.equal(listing.accountID, sharing.session.account.id)
      && Self.sameURL(listing.server, sharing.session.account.server)
      && Self.sameSpace(listing.space, sharing.space)
      && Self.equal(listing.item.id, sharing.item.id)
      && Self.sameURL(listing.item.url, sharing.item.url)
      && listing.item.isFolder == sharing.item.isFolder
      && !listing.item.isEncryptedBoundary
  }

  static func equal(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }
  static func sameURL(_ lhs: URL, _ rhs: URL) -> Bool {
    equal(lhs.absoluteString, rhs.absoluteString)
  }
  static func sameSpace(_ lhs: CloudSpace, _ rhs: CloudSpace) -> Bool {
    equal(lhs.id, rhs.id) && equal(lhs.rootItemID, rhs.rootItemID)
      && sameURL(lhs.davRoot, rhs.davRoot)
  }
  static func sameItem(_ lhs: CloudItem, _ rhs: CloudItem) -> Bool {
    lhs == rhs && equal(lhs.id, rhs.id) && equal(lhs.name, rhs.name) && sameURL(lhs.url, rhs.url)
      && bytes(lhs.etag) == bytes(rhs.etag) && bytes(lhs.permissions) == bytes(rhs.permissions)
  }
  static func validID(_ value: String) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= 4_096
      && !value.contains("\\")
      && !value.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
        $0.isEmpty || $0 == "." || $0 == ".."
      })
      && !value.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.union(.newlines).contains($0)
      })
  }
  private static func bytes(_ text: String?) -> Data? { text.map { Data($0.utf8) } }
}

enum AccountGuestPermissionsError: Error, Equatable, LocalizedError {
  case unavailable, sampleAccount
  var errorDescription: String? {
    switch self {
    case .unavailable: "This account, Space or item changed. Close Sharing and open it again."
    case .sampleAccount: "These are sample files. Guest invitations need a connected server."
    }
  }
}

@MainActor
struct GuestPermissionsServices {
  let context: GuestPermissionsContext
  let current: @MainActor () -> Bool
  let canBegin: @MainActor () -> Bool
  let invalidations: AnyPublisher<Void, Never>
  let list: @MainActor () async throws -> GuestPermissionsListing
}

extension AppStore {
  func guestPermissionsContext(for sharing: ItemSharingContext) -> GuestPermissionsContext? {
    guard let folder else { return nil }
    let context = GuestPermissionsContext(sharing: sharing, folder: folder)
    return guestPermissionsContextIsCurrent(context) ? context : nil
  }

  func guestPermissionsContextIsCurrent(_ context: GuestPermissionsContext) -> Bool {
    let sharing = context.sharing
    let account = sharing.session.account
    guard !loading, sharingContextIsCurrent(sharing),
      selectedAccount.map({ sameGuestAccount($0, account) }) == true,
      accounts.contains(where: { sameGuestAccount($0, account) }),
      selectedSpace.map({ sameCapturedGuestSpace($0, sharing.space) }) == true,
      spaces.contains(where: { sameCapturedGuestSpace($0, sharing.space) }),
      folder.map({ GuestPermissionsContext.sameURL($0, context.folder) }) == true,
      items.contains(where: { GuestPermissionsContext.sameItem($0, sharing.item) }),
      GuestPermissionsContext.validID(sharing.space.id),
      GuestPermissionsContext.validID(sharing.space.rootItemID),
      GuestPermissionsContext.validID(sharing.item.id),
      !sharing.item.id.utf8.elementsEqual(sharing.space.rootItemID.utf8)
    else { return false }
    let client = OpenCloudClient(account: guestCloudAccount(account))
    guard
      let child = try? client.childURL(
        name: sharing.item.name, parent: context.folder, in: sharing.space)
    else { return false }
    if GuestPermissionsContext.sameURL(child, sharing.item.url) { return true }
    // DAV collection hrefs can end in a slash. Keep that exact captured URL.
    return sharing.item.isFolder && !child.hasDirectoryPath
      && GuestPermissionsContext.equal(child.absoluteString + "/", sharing.item.url.absoluteString)
  }

  func guestPermissionsServices(context: GuestPermissionsContext) -> GuestPermissionsServices {
    let account = context.sharing.session.account
    let item = context.sharing.item
    let space = context.sharing.space
    let client = GuestPermissionsClient(account: guestCloudAccount(account))
    return GuestPermissionsServices(
      context: context,
      current: { [weak self] in self?.guestPermissionsContextIsCurrent(context) == true },
      canBegin: { true }, invalidations: objectWillChange.map { _ in () }.eraseToAnyPublisher(),
      list: {
        try await self.checkedGuestPermissions(
          context: context, authorization: { try await self.credential(account) },
          list: { try await client.list(for: item, in: space, credential: $0) })
      })
  }

  func checkedGuestPermissions(
    context: GuestPermissionsContext,
    authorization: @MainActor () async throws -> AccessCredential,
    list: @escaping @Sendable (AccessCredential) async throws -> GuestPermissionsListing
  ) async throws -> GuestPermissionsListing {
    try requireGuestPermissions(context)
    guard !isUITest else { throw AccountGuestPermissionsError.sampleAccount }
    let credential: AccessCredential
    do { credential = try await authorization() } catch {
      try requireGuestPermissions(context)
      throw error
    }
    try requireGuestPermissions(context)
    let result: GuestPermissionsListing
    do { result = try await network { try await list(credential) } } catch {
      try requireGuestPermissions(context)
      throw error
    }
    try requireGuestPermissions(context)
    guard context.accepts(result) else { throw CloudError.invalidResponse }
    return result
  }

  private func requireGuestPermissions(_ context: GuestPermissionsContext) throws {
    try Task.checkCancellation()
    guard guestPermissionsContextIsCurrent(context) else {
      throw AccountGuestPermissionsError.unavailable
    }
  }
  private func guestCloudAccount(_ account: SavedAccount) -> CloudAccount {
    CloudAccount(id: account.id, server: account.server, displayName: account.displayName)
  }
  private func sameGuestAccount(_ lhs: SavedAccount, _ rhs: SavedAccount) -> Bool {
    lhs == rhs && GuestPermissionsContext.equal(lhs.id, rhs.id)
      && GuestPermissionsContext.sameURL(lhs.server, rhs.server)
      && GuestPermissionsContext.equal(lhs.username, rhs.username)
      && GuestPermissionsContext.equal(lhs.displayName, rhs.displayName)
  }
  private func sameCapturedGuestSpace(_ lhs: CloudSpace, _ rhs: CloudSpace) -> Bool {
    GuestPermissionsContext.sameSpace(lhs, rhs) && GuestPermissionsContext.equal(lhs.name, rhs.name)
  }
}
