import Foundation

@testable import RaiunCore

actor InternalShareRecordingTransport: HTTPTransport {
  enum Reply: Sendable {
    case response(HTTPResponse)
    case failure, cancelled
  }
  private var replies: [Reply]
  private var requests: [URLRequest] = []
  private var bounds: [Int] = []
  private let cancelAt: Int?

  init(_ replies: [Reply], cancelAt: Int? = nil) {
    self.replies = replies
    self.cancelAt = cancelAt
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    if requests.count == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
    guard !replies.isEmpty else { throw CloudError.network }
    switch replies.removeFirst() {
    case .response(let value): return value
    case .failure:
      throw NSError(
        domain: "Synthetic", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "private-server-and-recipient"])
    case .cancelled: throw CancellationError()
    }
  }

  func recorded() -> [URLRequest] { requests }
  func limits() -> [Int] { bounds }
}

enum InternalShareFixtures {
  static func context(
    _ item: CloudItem, account: CloudAccount = ItemSharingFixtures.account,
    space: CloudSpace = ItemSharingFixtures.space, id: UUID = UUID(), query: String = "people"
  ) -> RecipientSearchContext {
    RecipientSearchContext(
      id: id, accountID: account.id, server: account.server, query: query,
      space: space, resourceID: item.id, itemURL: item.url, isFolder: item.isFolder)
  }

  static func recipient(
    _ context: RecipientSearchContext, id: String = "person", kind: RecipientKind = .user
  ) -> ShareRecipient {
    ShareRecipient(
      context: context, kind: kind, id: id, label: "Synthetic recipient",
      additionalInfo: nil, exact: true)
  }

  static func share(
    id: String = "share/id", item: CloudItem = ItemSharingFixtures.item(),
    recipient: String = "person", kind: Int = 0, permissions: Int = 1
  ) -> [String: Any] {
    var row = ItemSharingFixtures.share(
      id: id, source: item.id, type: kind, permissions: permissions)
    row["share_with"] = recipient
    row["item_type"] = item.isFolder ? "folder" : "file"
    if kind == 0 { row["share_with_user_type"] = 0 }
    return row
  }

  static func captured(_ row: [String: Any], item: CloudItem = ItemSharingFixtures.item()) throws
    -> ItemShareRow
  {
    let rows = try ItemSharingParser.rows(ItemSharingFixtures.ocs([row]), resourceID: item.id)
    guard let row = rows.first else { throw CloudError.invalidResponse }
    return row
  }

  static func inspection(_ item: CloudItem, rows: [[String: Any]] = [])
    -> [InternalShareRecordingTransport.Reply]
  {
    [
      .response(ItemSharingFixtures.capability()), .response(ItemSharingFixtures.discovery()),
      .response(
        ItemSharingFixtures.listing([
          ItemSharingFixtures.rootRow(),
          ItemSharingFixtures.row(item.url, id: item.id, folder: item.isFolder),
        ])),
      .response(ItemSharingFixtures.ocs(rows)),
    ]
  }
}
