import Foundation
import Synchronization

@testable import RaiunCore

final class GuestCreateTestClock: Sendable {
  private let reads = Mutex(0)
  func now() -> Date {
    reads.withLock { count in
      count += 1
      return count == 1 ? GuestCreateFixtures.now : Date(timeIntervalSince1970: 2_000_000_000)
    }
  }
}

actor GuestCreateFixtureTransport: HTTPTransport {
  private var replies: [HTTPResponse]
  private let cancelAt: Int?
  private let failAt: Int?
  private var requests: [URLRequest] = []
  private var bounds: [Int] = []

  init(_ replies: [HTTPResponse], cancelAt: Int? = nil, failAt: Int? = nil) {
    self.replies = replies
    self.cancelAt = cancelAt
    self.failAt = failAt
  }
  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    if requests.count == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
    if requests.count == failAt { throw CloudError.network }
    guard !replies.isEmpty else { throw CloudError.invalidResponse }
    return replies.removeFirst()
  }
  func recorded() -> ([URLRequest], [Int]) { (requests, bounds) }
}

enum GuestCreateFixtures {
  static let now = Date(timeIntervalSince1970: 1_700_000_000)
  static let viewer = GuestPermissionsFixtures.viewer
  static let editor = "2d00ce52-1fc2-4dbc-8b95-a73b73395f5a"
  static let expiry = "2027-02-01T12:00:00Z"
  static var draft: GuestInvitationCreateDraft {
    GuestInvitationCreateDraft(
      email: "Guest@Example.TEST", roleID: viewer, expirationDateTime: expiry)
  }
  static let actionKey = "@libre.graph.permissions.actions.allowedValues"
  static let createAction = "libre.graph/driveItem/permissions/create"

  static func preflight(extra: [String: Any] = [:], rows: [[String: Any]] = []) -> HTTPResponse {
    var root: [String: Any] = [
      actionKey: [createAction, "libre.graph/driveItem/permissions/read"],
      GuestPermissionsFixtures.roleKey: GuestPermissionsFixtures.roles, "value": rows,
    ]
    root.merge(extra) { _, new in new }
    return GuestPermissionsFixtures.json(root)
  }
  static func created(extra: [String: Any] = [:]) -> HTTPResponse {
    GuestPermissionsFixtures.json(["value": [GuestPermissionsFixtures.guest(extra: extra)]])
  }
  static func metadata(item: CloudItem? = nil, preflight: HTTPResponse? = nil) -> [HTTPResponse] {
    [ItemSharingFixtures.capability(["api_enabled": true, "guest_links": ["enabled": true]])]
      + FileVersionsFixtures.metadata(current: item)
      + [preflight ?? Self.preflight()]
  }
  static func client(_ transport: GuestCreateFixtureTransport) -> GuestInvitationCreateClient {
    GuestInvitationCreateClient(
      account: FileVersionsFixtures.account, metadataTransport: transport,
      permissionsTransport: transport, createTransport: transport, now: { Self.now })
  }
}
