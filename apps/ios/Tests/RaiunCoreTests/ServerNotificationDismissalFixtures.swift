import Foundation

@testable import RaiunCore

enum NotificationDismissalFixtures {
  static let account = CloudAccount(
    id: "notifications-account", server: URL(string: "https://notifications.example.test/install")!,
    displayName: "Synthetic")
  static let credential = AccessCredential.bearer("fixture-only")

  static func inbox(_ ids: [String]) throws -> HTTPResponse {
    let rows: [[String: Any]] = ids.map {
      [
        "notification_id": $0, "datetime": "2026-10-03T12:00:00Z",
        "subject": "Synthetic notice", "message": "Literal <text>",
      ]
    }
    return HTTPResponse(
      status: 200,
      body: try JSONSerialization.data(withJSONObject: [
        "ocs": ["meta": ["statuscode": 200], "data": rows]
      ]))
  }

  static func selection(
    _ ids: [String], account: CloudAccount = NotificationDismissalFixtures.account
  ) -> ServerNotificationDismissalSelection {
    ServerNotificationDismissalSelection(account: account, ids: ids)
  }

  static func client(_ transport: any HTTPTransport) -> ServerNotificationDismissalClient {
    ServerNotificationDismissalClient(
      account: account, inboxTransport: transport, dismissalTransport: transport)
  }
}
