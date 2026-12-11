import Combine
import Foundation
import RaiunCore

struct FileVersionsContext: Identifiable, Sendable {
  let id = UUID()
  let session: AccountSearchContext
  let space: CloudSpace
  let folder: URL
  let item: CloudItem

  func accepts(_ listing: FileVersionListing) -> Bool {
    listing.accountID.utf8.elementsEqual(session.account.id.utf8)
      && Self.sameSpace(listing.space, space) && Self.sameSource(listing.item, item)
  }

  static func sameSpace(_ lhs: CloudSpace, _ rhs: CloudSpace) -> Bool {
    lhs.id.utf8.elementsEqual(rhs.id.utf8)
      && lhs.rootItemID.utf8.elementsEqual(rhs.rootItemID.utf8)
      && sameURL(lhs.davRoot, rhs.davRoot)
  }

  static func sameSource(_ lhs: CloudItem, _ rhs: CloudItem) -> Bool {
    ordinaryVersion(lhs) && ordinaryVersion(rhs)
      && lhs.id.utf8.elementsEqual(rhs.id.utf8)
      && lhs.name.utf8.elementsEqual(rhs.name.utf8) && sameURL(lhs.url, rhs.url)
      && lhs.size == rhs.size && bytes(lhs.etag) == bytes(rhs.etag)
  }

  static func sameCapturedItem(_ lhs: CloudItem, _ rhs: CloudItem) -> Bool {
    lhs == rhs && sameSource(lhs, rhs) && bytes(lhs.permissions) == bytes(rhs.permissions)
  }

  static func sameURL(_ lhs: URL, _ rhs: URL) -> Bool {
    lhs.absoluteString.utf8.elementsEqual(rhs.absoluteString.utf8)
  }

  private static func bytes(_ value: String?) -> Data? { value.map { Data($0.utf8) } }

  static func ordinaryVersion(_ item: CloudItem) -> Bool {
    guard !item.isFolder, !item.isEncryptedBoundary, let size = item.size, size >= 0,
      !item.id.isEmpty, item.id.utf8.count <= 4_096,
      let etag = item.etag, etag.utf8.count >= 2, etag.first == "\"", etag.last == "\""
    else { return false }
    // Match the core strong-ETag grammar without normalizing an opaque version.
    return etag.dropFirst().dropLast().unicodeScalars.allSatisfy {
      $0.value == 0x21 || (0x23...0x7e).contains($0.value) || (0x80...0xff).contains($0.value)
    }
  }
}

enum AccountFileVersionsError: Error, Equatable, LocalizedError {
  case unavailable, sampleAccount

  var errorDescription: String? {
    switch self {
    case .unavailable:
      "This account, Space or file changed. Close Version history and open it again."
    case .sampleAccount: "These are sample files. Version history needs a connected server."
    }
  }
}

@MainActor
struct FileVersionsServices {
  let context: FileVersionsContext
  let current: @MainActor () -> Bool
  let invalidations: AnyPublisher<Void, Never>
  let list: @MainActor () async throws -> FileVersionListing
}

extension AppStore {
  func fileVersionsContext(for item: CloudItem) -> FileVersionsContext? {
    guard let session = searchContext(), let space = selectedSpace, let folder else { return nil }
    let context = FileVersionsContext(session: session, space: space, folder: folder, item: item)
    return fileVersionsContextIsCurrent(context) ? context : nil
  }

  func fileVersionsContextIsCurrent(_ context: FileVersionsContext) -> Bool {
    let account = context.session.account
    guard !loading, searchContextIsCurrent(context.session),
      selectedAccount.map({ sameFileVersionsAccount($0, account) }) == true,
      accounts.contains(where: { sameFileVersionsAccount($0, account) }),
      selectedSpace.map({ sameCapturedVersionsSpace($0, context.space) }) == true,
      spaces.contains(where: { sameCapturedVersionsSpace($0, context.space) }),
      folder.map({ FileVersionsContext.sameURL($0, context.folder) }) == true,
      items.contains(where: { FileVersionsContext.sameCapturedItem($0, context.item) })
    else { return false }
    let client = OpenCloudClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    guard
      let child = try? client.childURL(
        name: context.item.name, parent: context.folder, in: context.space)
    else { return false }
    return FileVersionsContext.sameURL(child, context.item.url)
  }

  func fileVersionsServices(context: FileVersionsContext) throws -> FileVersionsServices {
    try requireFileVersions(context)
    guard !isUITest else { throw AccountFileVersionsError.sampleAccount }
    let account = context.session.account
    let item = context.item
    let space = context.space
    let client = FileVersionsClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    return FileVersionsServices(
      context: context, current: { self.fileVersionsContextIsCurrent(context) },
      invalidations: objectWillChange.map { _ in () }.eraseToAnyPublisher(),
      list: {
        try await self.checkedFileVersions(
          context: context, authorization: { try await self.credential(account) },
          list: { try await client.list(for: item, in: space, credential: $0) })
      })
  }

  /// The registry cancels network work; every await also rechecks the captured source.
  func checkedFileVersions(
    context: FileVersionsContext,
    authorization: @MainActor () async throws -> AccessCredential,
    list: @escaping @Sendable (AccessCredential) async throws -> FileVersionListing
  ) async throws -> FileVersionListing {
    try requireFileVersions(context)
    guard !isUITest else { throw AccountFileVersionsError.sampleAccount }
    let credential: AccessCredential
    do { credential = try await authorization() } catch {
      try requireFileVersions(context)
      throw error
    }
    try requireFileVersions(context)
    let listing: FileVersionListing
    do { listing = try await network { try await list(credential) } } catch {
      try requireFileVersions(context)
      throw error
    }
    try requireFileVersions(context)
    guard context.accepts(listing) else { throw CloudError.invalidResponse }
    return listing
  }

  private func requireFileVersions(_ context: FileVersionsContext) throws {
    try Task.checkCancellation()
    guard fileVersionsContextIsCurrent(context) else { throw AccountFileVersionsError.unavailable }
  }

  private func sameFileVersionsAccount(_ lhs: SavedAccount, _ rhs: SavedAccount) -> Bool {
    lhs == rhs && lhs.id.utf8.elementsEqual(rhs.id.utf8)
      && FileVersionsContext.sameURL(lhs.server, rhs.server)
      && lhs.username.utf8.elementsEqual(rhs.username.utf8)
      && lhs.displayName.utf8.elementsEqual(rhs.displayName.utf8)
  }

  private func sameCapturedVersionsSpace(_ lhs: CloudSpace, _ rhs: CloudSpace) -> Bool {
    FileVersionsContext.sameSpace(lhs, rhs) && lhs.name.utf8.elementsEqual(rhs.name.utf8)
  }
}
