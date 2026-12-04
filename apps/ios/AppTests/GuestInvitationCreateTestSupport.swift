#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  actor GuestInvitationAppTransport: HTTPTransport {
    let data: FavoritesHostData
    private let base: GuestPermissionsHostTransport
    private let allowsPost: Bool
    private var guests: [GuestPermission] = []
    private var requests: [URLRequest] = []
    init(data: FavoritesHostData, allowsPost: Bool = false) {
      self.data = data
      self.base = GuestPermissionsHostTransport(data: data, empty: true)
      self.allowsPost = allowsPost
    }
    func recorded() -> [URLRequest] { requests }
    func setGuests(_ value: [GuestPermission]) { guests = value }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
      requests.append(request)
      if request.httpMethod == "POST" {
        guard allowsPost, request.url?.lastPathComponent == "invite",
          let body = request.httpBody,
          let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
          let roles = object["roles"] as? [String], roles.count == 1,
          let recipients = object["recipients"] as? [[String: String]], recipients.count == 1,
          let email = recipients[0]["email"]
        else { throw CloudError.invalidResponse }
        let guest = GuestPermission(
          id: "created-invitation", email: email.lowercased(), roles: roles,
          expirationDateTime: object["expirationDateTime"] as? String)
        guests.append(guest)
        return try json(["value": [Self.row(guest)]])
      }
      let response = try await base.send(request, maximumResponseBytes: maximumResponseBytes)
      guard request.url?.lastPathComponent == "permissions" else { return response }
      guard var root = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
      else { throw CloudError.invalidResponse }
      root["value"] = guests.map(Self.row)
      root["@libre.graph.permissions.actions.allowedValues"] = [
        "libre.graph/driveItem/permissions/create"
      ]
      return try json(root)
    }
    private static func row(_ guest: GuestPermission) -> [String: Any] {
      var row: [String: Any] = [
        "id": guest.id, "roles": guest.roles,
        "grantedToV2": ["user": ["id": guest.email, "@libre.graph.userType": "Guest"]],
      ]
      if let expiry = guest.expirationDateTime {
        row["expirationDateTime"] = expiry
      } else {
        row["expirationDateTime"] = NSNull()
      }
      return row
    }
    private func json(_ root: [String: Any]) throws -> HTTPResponse {
      HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: root))
    }
  }

  @MainActor
  struct GuestInvitationAppHarness {
    static let role = "b1e2218d-eef8-4d4c-b82d-0f1a1b48f3b5"
    let base: GuestPermissionsHarness
    let source: GuestPermissionsContext
    let transport: GuestInvitationAppTransport
    var store: AppStore { base.store }
    var model: GuestInvitationCreateController { store.guestInvitations }
    var draft: GuestInvitationCreateDraft {
      GuestInvitationCreateDraft(email: "New.Guest@Example.TEST", roleID: Self.role)
    }
    init(sample: Bool = false, allowsPost: Bool = false) throws {
      let base = GuestPermissionsHarness(sample: sample)
      self.base = base
      self.source = try base.context()
      self.transport = GuestInvitationAppTransport(data: base.data, allowsPost: allowsPost)
    }
    func listing() async throws -> GuestPermissionsListing {
      try await GuestPermissionsClient(
        account: base.data.cloud, transport: transport, permissionsTransport: transport
      )
      .list(for: base.data.item, in: base.data.space, credential: .bearer("fixture-only"))
    }
    func receipt() -> GuestInvitationCreateReceipt {
      GuestInvitationCreateReceipt(
        accountID: base.data.account.id, server: base.data.server, space: base.data.space,
        item: base.data.item,
        permission: GuestPermission(
          id: "created-invitation", email: draft.email.lowercased(), roles: [Self.role],
          expirationDateTime: nil))
    }
    func present(_ context: GuestPermissionsContext? = nil) {
      model.present(using: store.guestPermissionsServices(context: context ?? source))
    }
    func freshRead(context: GuestPermissionsContext? = nil, boundary: UUID? = nil) async throws
      -> GuestInventoryObservation
    {
      let context = context ?? source
      let reader = GuestPermissionsController()
      let real = store.guestPermissionsServices(context: context)
      let work = reader.load(
        using: GuestPermissionsServices(
          context: context, current: real.current, canBegin: { true },
          invalidations: real.invalidations,
          list: { try await listing() }), mutationBoundary: boundary ?? model.inventoryBoundary)
      await work?.value
      return try XCTUnwrap(reader.completedRead)
    }
    func form(context: GuestPermissionsContext? = nil) async throws -> GuestInvitationFormContext {
      let context = context ?? source
      present(context)
      let read = try await freshRead(context: context)
      model.observed(read, presentationID: context.sharing.id)
      return try XCTUnwrap(model.openForm(presentationID: context.sharing.id, readID: read.id))
    }
    func services(
      context: GuestPermissionsContext? = nil, canBegin: @escaping @MainActor () -> Bool = { true },
      create: @escaping @MainActor (GuestInvitationCreateDraft) async throws ->
        GuestInvitationCreateReceipt,
      refresh: @escaping @MainActor (UUID) async -> GuestInventoryObservation? = { _ in nil }
    ) -> GuestInvitationCreateServices {
      let context = context ?? source
      let read = store.guestPermissionsServices(context: context)
      return GuestInvitationCreateServices(
        context: context, current: read.current, canBegin: canBegin,
        create: create, refresh: refresh)
    }
  }

  @MainActor
  final class GuestInvitationAppEffects {
    var creates = 0
    var refreshes = 0
    var read: GuestInventoryObservation?
    var reenteredDraft: GuestInvitationCreateDraft?
    var currentChecks = 0
    var cleared = false
  }
#endif
