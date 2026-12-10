import Foundation

public enum TrashPurgeError: Error, Equatable, Sendable, LocalizedError {
  case staleTarget, outcomeUncertain

  public var errorDescription: String? {
    switch self {
    case .staleTarget:
      "This deleted item changed or is no longer available. Refresh Deleted files before continuing."
    case .outcomeUncertain:
      "The permanent deletion could not be confirmed. Refresh Deleted files before deciding whether to try again."
    }
  }
}

/// An exact-item server acknowledgement, not a refreshed inventory or a storage erasure attestation.
public struct TrashPurgeAcknowledgement: Sendable {
  public let accountID: String
  public let spaceID: String
  public let entryID: String
}

/// Explicit single-item permanent deletion. Callers own user confirmation and session admission.
/// A folder purge includes its descendants and revisions. Never automatically retry this operation.
public struct TrashPurgeClient: Sendable {
  private let account: CloudAccount
  private let metadataTransport: any HTTPTransport
  private let actionTransport: any HTTPTransport
  private static let maximumResponseBytes = 4_096

  public init(
    account: CloudAccount, metadataTransport: any HTTPTransport = URLSessionTransport(),
    actionTransport: any HTTPTransport = URLSessionTransport()
  ) {
    self.account = account
    self.metadataTransport = metadataTransport
    self.actionTransport = actionTransport
  }

  /// A fresh complete inventory must still contain the exact captured entry and metadata.
  /// This preflight is not atomic with DELETE; the protocol provides no conditional purge token.
  /// After outcomeUncertain, explicitly read a new inventory and obtain a new user decision.
  public func permanentlyDelete(
    _ entry: TrashEntry, from captured: TrashListing, credential: AccessCredential
  ) async throws -> TrashPurgeAcknowledgement {
    try Task.checkCancellation()
    guard captured.accountID.utf8.elementsEqual(account.id.utf8),
      entry.accountID.utf8.elementsEqual(account.id.utf8),
      entry.spaceID.utf8.elementsEqual(captured.space.id.utf8),
      Self.containsExactEntry(entry, in: captured)
    else { throw TrashPurgeError.staleTarget }
    let endpoint = try TrashEndpoint(account: account, space: captured.space)
    let target = try Self.target(entry.id, endpoint: endpoint)
    let fresh = try await TrashClient(account: account, transport: metadataTransport)
      .inventory(in: captured.space, credential: credential)
    try Task.checkCancellation()
    guard fresh.entries.filter({ Self.sameEntry($0, entry) }).count == 1 else {
      throw TrashPurgeError.staleTarget
    }
    var request = URLRequest(url: target)
    request.httpMethod = "DELETE"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/xml", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    try Task.checkCancellation()
    // Entering send is the conservative dispatch boundary. Even cancellation or an error
    // response cannot authorize an automatic retry or prove the server left bytes untouched.
    do {
      let response = try await actionTransport.send(
        request, maximumResponseBytes: Self.maximumResponseBytes)
      try Task.checkCancellation()
      guard response.status == 204, response.body.isEmpty, response.contentRange == nil else {
        throw TrashPurgeError.outcomeUncertain
      }
      try Task.checkCancellation()
      return TrashPurgeAcknowledgement(
        accountID: account.id, spaceID: captured.space.id, entryID: entry.id)
    } catch { throw TrashPurgeError.outcomeUncertain }
  }

  /// A captured item must occur once under its byte-exact ID and retain the reviewed metadata.
  public static func containsExactEntry(_ entry: TrashEntry, in listing: TrashListing) -> Bool {
    let matches = listing.entries.filter { $0.id.utf8.elementsEqual(entry.id.utf8) }
    return matches.count == 1 && matches.contains { sameEntry($0, entry) }
  }

  private static func target(_ id: String, endpoint: TrashEndpoint) throws -> URL {
    guard !id.isEmpty, id.utf8.count <= 4_096,
      !id.contains(where: { "*?[]".contains($0) })
    else { throw CloudError.invalidEndpoint }
    do { try EndpointPolicy.validateName(id) } catch CloudError.vaultUnsupported {
      // An opaque key ending in .vault is not a request to read or decrypt vault content.
    }
    let url = endpoint.url.appendingPathComponent(id)
    guard TrashEndpoint.exactPath(url) == TrashEndpoint.exactPath(endpoint.url) + [Data(id.utf8)],
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.query == nil, parts.fragment == nil
    else { throw CloudError.invalidEndpoint }
    _ = try endpoint.responseURL(url.absoluteString)
    return url
  }

  private static func sameEntry(_ left: TrashEntry, _ right: TrashEntry) -> Bool {
    left.accountID.utf8.elementsEqual(right.accountID.utf8)
      && left.spaceID.utf8.elementsEqual(right.spaceID.utf8)
      && left.id.utf8.elementsEqual(right.id.utf8)
      && left.name.utf8.elementsEqual(right.name.utf8)
      && sameOptionalText(left.originalPath, right.originalPath)
      && left.isFolder == right.isFolder && left.deletedAt == right.deletedAt
      && left.size == right.size && left.encryption == right.encryption
  }

  private static func sameOptionalText(_ left: String?, _ right: String?) -> Bool {
    switch (left, right) {
    case (.none, .none): true
    case (.some(let left), .some(let right)): left.utf8.elementsEqual(right.utf8)
    default: false
    }
  }
}
