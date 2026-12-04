#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  actor GuestPermissionsHostTransport: HTTPTransport {
    let data: FavoritesHostData
    private let empty: Bool
    private var requests: [URLRequest] = []
    init(data: FavoritesHostData, empty: Bool = false) {
      self.data = data
      self.empty = empty
    }
    func recorded() -> [URLRequest] { requests }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      try Task.checkCancellation()
      requests.append(request)
      guard request.httpMethod == "GET" || request.httpMethod == "PROPFIND" else {
        throw CloudError.invalidResponse
      }
      let path = request.url!.path
      if path.hasSuffix("/capabilities") {
        return try json([
          "ocs": [
            "meta": ["statuscode": 100],
            "data": [
              "capabilities": [
                "files_sharing": ["api_enabled": true, "guest_links": ["enabled": true]]
              ]
            ],
          ]
        ])
      }
      if path.hasSuffix("/permissions") {
        let role = "b1e2218d-eef8-4d4c-b82d-0f1a1b48f3b5"
        var root: [String: Any] = [
          "@libre.graph.permissions.roles.allowedValues": [["id": role, "displayName": "Can view"]]
        ]
        if !empty {
          root["value"] = [
            [
              "id": "permission-é", "roles": [role], "expirationDateTime": "2027-02-01T12:00:00Z",
              "grantedToV2": [
                "user": ["id": "guest@example.test", "@libre.graph.userType": "Guest"]
              ],
            ]
          ]
        }
        return try json(root)
      }
      if request.httpMethod == "PROPFIND" {
        func row(_ url: URL, id: String, folder: Bool) -> String {
          """
          <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
          <oc:fileid>\(id)</oc:fileid><d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
          <d:getcontentlength>12</d:getcontentlength><d:getetag>&quot;v1&quot;</d:getetag>
          <v:integrity-id/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
          """
        }
        return HTTPResponse(
          status: 207,
          body: Data(
            """
            <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
            \(row(data.space.davRoot, id: data.space.rootItemID, folder: true))
            \(row(data.item.url, id: data.item.id, folder: data.folder))</d:multistatus>
            """.utf8))
      }
      guard path.hasSuffix("/drives") else { throw CloudError.invalidResponse }
      return try json([
        "value": [
          [
            "id": data.space.id, "name": data.space.name,
            "root": ["id": data.space.rootItemID, "webDavUrl": data.space.davRoot.absoluteString],
          ]
        ]
      ])
    }
    private func json(_ root: [String: Any]) throws -> HTTPResponse {
      HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: root))
    }
  }

  @MainActor
  struct GuestPermissionsHarness {
    let store = AppStore()
    let data: FavoritesHostData
    init(folder: Bool = false, sample: Bool = false) {
      data = FavoritesHostData(folder: folder)
      store.adoptUITest(
        account: data.account, space: data.space, items: [data.item], sampleMode: sample)
    }
    func context() throws -> GuestPermissionsContext {
      let sharing = try XCTUnwrap(store.sharingContext(for: data.item))
      return try XCTUnwrap(store.guestPermissionsContext(for: sharing))
    }
    func listing(empty: Bool = false) async throws -> GuestPermissionsListing {
      let transport = GuestPermissionsHostTransport(data: data, empty: empty)
      return try await GuestPermissionsClient(
        account: data.cloud, transport: transport, permissionsTransport: transport
      ).list(for: data.item, in: data.space, credential: .bearer("fixture-only"))
    }
    func services(
      context: GuestPermissionsContext, canBegin: @escaping @MainActor () -> Bool = { true },
      list: @escaping @MainActor () async throws -> GuestPermissionsListing
    ) -> GuestPermissionsServices {
      let real = store.guestPermissionsServices(context: context)
      return GuestPermissionsServices(
        context: context, current: real.current, canBegin: canBegin,
        invalidations: real.invalidations, list: list)
    }
  }
#endif
