#if DEBUG
  import Combine
  import Foundation
  @testable import RaiunCore
  @testable import Raiun

  @MainActor
  final class NotificationDismissalHarness {
    let store = AppStore()
    let account = SavedAccount(
      id: "notifications-test",
      server: URL(string: "https://notifications.example.invalid/install")!,
      username: "fixture", displayName: "Synthetic account")
    var active = true
    var authorizations = 0
    let changes = PassthroughSubject<Void, Never>()
    var space: CloudSpace {
      CloudSpace(
        id: "space", name: "Personal",
        davRoot: account.server.appendingPathComponent("dav/spaces/root"), rootItemID: "root")
    }
    init(sample: Bool = false) {
      store.adoptUITest(account: account, space: space, items: [], sampleMode: sample)
    }
    var context: AccountSearchContext { store.notificationsContext()! }
    var row: ServerNotification { Self.rows(["selected"])[0] }
    func changeAccount() {
      store.adoptUITest(
        account: SavedAccount(
          id: "other", server: account.server, username: "other", displayName: "Other"),
        space: space, items: [], sampleMode: false)
    }
    func services(
      context: AccountSearchContext? = nil,
      dismiss: @escaping @MainActor ([String]) async throws -> Void = { _ in }
    ) -> NotificationDismissalServices {
      NotificationDismissalServices(
        context: context ?? self.context, current: { self.active },
        invalidations: changes.eraseToAnyPublisher(), dismiss: dismiss)
    }
    static func rows(_ ids: [String]) -> [ServerNotification] {
      // Fixed display records for controller tests; service tests use the real core client below.
      ids.map { id in
        ServerNotification(
          id: id, subject: "Named notice <literal>", message: "Message {plain}",
          recordedAt: Date(timeIntervalSince1970: 10), isShare: true)
      }
    }
    func client(_ transport: NotificationDismissalTestTransport)
      -> ServerNotificationDismissalClient
    {
      ServerNotificationDismissalClient(
        account: CloudAccount(
          id: account.id, server: account.server, displayName: account.displayName),
        inboxTransport: transport, dismissalTransport: transport)
    }
  }

  actor NotificationDismissalTestTransport: HTTPTransport {
    private var requests: [URLRequest] = []
    private let inboxIDs: [String]
    init(inboxIDs: [String] = ["selected"]) { self.inboxIDs = inboxIDs }

    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      requests.append(request)
      if request.httpMethod == "DELETE" { return HTTPResponse(status: 200, body: Data()) }
      guard request.httpMethod == "GET" else { throw CloudError.invalidResponse }
      let rows = inboxIDs.map { ["notification_id": $0, "datetime": "2026-10-03T12:00:00Z"] }
      let body = try JSONSerialization.data(
        withJSONObject: ["ocs": ["meta": ["statuscode": 200], "data": rows]])
      return HTTPResponse(status: 200, body: body)
    }

    func methods() -> [String?] { requests.map(\.httpMethod) }

    func deletedSelection() throws -> [String]? {
      guard let body = requests.first(where: { $0.httpMethod == "DELETE" })?.httpBody else {
        return nil
      }
      return try JSONDecoder().decode([String: [String]].self, from: body)["ids"]
    }
  }

  actor NotificationDismissalGate<Value: Sendable> {
    private var entered = false
    private var continuation: CheckedContinuation<Value, Never>?
    func value() async -> Value {
      entered = true
      return await withCheckedContinuation { continuation = $0 }
    }
    func hasEntered() -> Bool { entered }
    func release(_ value: Value) {
      continuation?.resume(returning: value)
      continuation = nil
    }
  }

  @MainActor
  func notificationDismissalWait(_ ready: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await ready()) {
      guard ContinuousClock.now < deadline else { throw NotificationDismissalWaitError.timeout }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
  private enum NotificationDismissalWaitError: Error { case timeout }
#endif
