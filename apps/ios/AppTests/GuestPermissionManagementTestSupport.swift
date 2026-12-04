#if DEBUG
  import Foundation
  import Combine
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  actor GuestManagementTransport: HTTPTransport {
    let data: FavoritesHostData
    private let base: GuestPermissionsHostTransport
    private let allowsWrites: Bool
    private var rows: [GuestPermission]
    private var methods: [String?] = []
    init(data: FavoritesHostData, allowsWrites: Bool = false) {
      self.data = data
      self.base = GuestPermissionsHostTransport(data: data)
      self.allowsWrites = allowsWrites
      rows = [
        GuestPermission(
          id: "permission-é", email: "guest@example.test",
          roles: ["b1e2218d-eef8-4d4c-b82d-0f1a1b48f3b5"],
          expirationDateTime: "2027-02-01T12:00:00Z")
      ]
    }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
      methods.append(request.httpMethod)
      if request.httpMethod == "PATCH" || request.httpMethod == "DELETE" {
        guard allowsWrites, request.url?.lastPathComponent == "permission-é", let old = rows.first
        else { throw CloudError.invalidResponse }
        if request.httpMethod == "DELETE" {
          rows = []
          return HTTPResponse(status: 204, body: Data())
        }
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let roles = try XCTUnwrap(object["roles"] as? [String])
        let value = GuestPermission(
          id: old.id, email: old.email, roles: roles,
          expirationDateTime: object["expirationDateTime"] as? String)
        rows = [value]
        return try json(Self.row(value))
      }
      guard request.httpMethod == "GET" || request.httpMethod == "PROPFIND" else {
        throw CloudError.invalidResponse
      }
      let response = try await base.send(request, maximumResponseBytes: maximumResponseBytes)
      guard request.url?.lastPathComponent == "permissions" else { return response }
      var root = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
      root["value"] = rows.map(Self.row)
      root["@libre.graph.permissions.actions.allowedValues"] = [
        "libre.graph/driveItem/permissions/update", "libre.graph/driveItem/permissions/delete",
      ]
      return try json(root)
    }
    func recorded() -> [String?] { methods }
    static func row(_ value: GuestPermission) -> [String: Any] {
      [
        "id": value.id, "roles": value.roles,
        "expirationDateTime": value.expirationDateTime.map { $0 as Any } ?? NSNull(),
        "grantedToV2": ["user": ["id": value.email, "@libre.graph.userType": "Guest"]],
      ]
    }
    private func json(_ root: [String: Any]) throws -> HTTPResponse {
      HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: root))
    }
  }

  @MainActor
  struct GuestManagementHarness {
    let base: GuestPermissionsHarness
    let source: GuestPermissionsContext
    let transport: GuestManagementTransport
    var model: GuestPermissionManagementController { base.store.guestInvitations.management }
    init(sample: Bool = false, allowsWrites: Bool = false) throws {
      let base = GuestPermissionsHarness(sample: sample)
      self.base = base
      source = try base.context()
      transport = GuestManagementTransport(data: base.data, allowsWrites: allowsWrites)
    }
    var client: GuestPermissionMutationClient {
      GuestPermissionMutationClient(
        account: base.data.cloud, metadataTransport: transport, permissionsTransport: transport,
        mutationTransport: transport)
    }
    func read() async throws -> GuestInventoryObservation {
      let listing = try await GuestPermissionsClient(
        account: base.data.cloud, transport: transport, permissionsTransport: transport
      )
      .list(for: base.data.item, in: base.data.space, credential: .bearer("fixture-only"))
      return GuestInventoryObservation(id: UUID(), mutationBoundary: UUID(), listing: listing)
    }
    func form(revoking: Bool) async throws -> GuestPermissionManagementContext {
      model.present(using: base.store.guestPermissionsServices(context: source))
      let read = try await read()
      model.observed(read, id: source.sharing.id, boundary: model.inventoryBoundary)
      let guest = try XCTUnwrap(read.listing.guests.first)
      return try XCTUnwrap(
        model.open(guest, id: source.sharing.id, readID: read.id, revoking: revoking))
    }
    func receipt(_ form: GuestPermissionManagementContext, draft: GuestPermissionUpdateDraft?)
      -> GuestPermissionMutationReceipt
    {
      GuestPermissionMutationReceipt(
        accountID: base.data.account.id, server: base.data.server, space: base.data.space,
        item: base.data.item,
        action: draft == nil ? .revoke : .update, previous: form.expected,
        updated: draft.map {
          GuestPermission(
            id: form.expected.id, email: form.expected.email, roles: [$0.roleID],
            expirationDateTime: $0.expirationDateTime)
        })
    }
    func services(
      canBegin: @escaping @MainActor () -> Bool = { true },
      _ mutate: @escaping @MainActor (GuestPermission, GuestPermissionUpdateDraft?) async throws ->
        GuestPermissionMutationReceipt
    ) -> GuestPermissionMutationServices {
      let read = base.store.guestPermissionsServices(context: source)
      return GuestPermissionMutationServices(
        context: source, current: read.current, canBegin: canBegin, mutate: mutate)
    }
  }
  @MainActor
  final class GuestManagementEffects {
    var calls = 0
    var active = true
    var drainStarted = false
    var drained = false
  }
  actor GuestManagementGate<Value: Sendable> {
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
  func guestManagementWait(_ ready: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await ready()) {
      guard ContinuousClock.now < deadline else { throw GuestManagementWaitError.timeout }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
  private enum GuestManagementWaitError: Error { case timeout }
#endif
