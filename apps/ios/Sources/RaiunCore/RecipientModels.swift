import Foundation

public enum RecipientKind: Int, Sendable {
  case user = 0
  case group = 1
}

/// One search and its freshly inspected ordinary target. This is not permission
/// to grant access; callers must recheck account admission before later actions.
public struct RecipientSearchContext: Sendable {
  public let id: UUID
  public let accountID: String
  public let server: URL
  public let query: String
  public let space: CloudSpace
  public let resourceID: String
  public let itemURL: URL
  public let isFolder: Bool
}

/// Selected directory metadata, never a free-form recipient or persisted grant.
/// Only core code can construct results; there is no public unchecked initializer.
public struct ShareRecipient: Sendable {
  public let context: RecipientSearchContext
  public let kind: RecipientKind
  public let id: String
  public let label: String
  public let additionalInfo: String?
  public let exact: Bool

  /// Kind and opaque identifier stay byte-exact, including Unicode spelling.
  public var key: Data { Data([UInt8(kind.rawValue)]) + Data(id.utf8) }
}

public enum RecipientSearchStatus: Equatable, Sendable {
  /// Only page one was requested. Refine the query for other results; an empty
  /// page never proves that an account-wide recipient does not exist.
  case firstPageRefineSearch
}

public struct RecipientSearchPage: Sendable {
  public let context: RecipientSearchContext
  public let recipients: [ShareRecipient]
  public let status: RecipientSearchStatus
}

public enum RecipientSearchError: Error, Equatable, Sendable, LocalizedError {
  case invalidQuery

  public var errorDescription: String? {
    "Enter at least two characters on one line, or use a shorter search."
  }
}
