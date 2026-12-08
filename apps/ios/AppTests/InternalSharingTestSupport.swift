#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest
  @testable import Raiun

  struct InternalSharingGrant: Sendable {
    let id: String
    let recipient: String
    let kind: Int
    let mask: Int
    let resource: String?
    let folder: Bool

    init(
      id: String = "grant", recipient: String = "person", kind: Int = 0, mask: Int = 1,
      resource: String? = nil, folder: Bool = false
    ) {
      self.id = id
      self.recipient = recipient
      self.kind = kind
      self.mask = mask
      self.resource = resource
      self.folder = folder
    }
  }

  actor InternalSharingFixtureTransport: HTTPTransport {
    let data: FavoritesHostData
    private var grant: InternalSharingGrant?
    private var requests: [URLRequest] = []
    init(_ data: FavoritesHostData) { self.data = data }
    func setGrant(_ grant: InternalSharingGrant?) { self.grant = grant }
    func recorded() -> [URLRequest] { requests }

    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      try Task.checkCancellation()
      requests.append(request)
      let path = request.url!.path
      if request.httpMethod == "POST" {
        var form = URLComponents()
        form.percentEncodedQuery = String(decoding: request.httpBody!, as: UTF8.self)
        let fields = Dictionary(uniqueKeysWithValues: form.queryItems!.map { ($0.name, $0.value!) })
        let created = InternalSharingGrant(
          recipient: fields["shareWith"]!, kind: Int(fields["shareType"]!)!,
          mask: Int(fields["permissions"]!)!, resource: fields["space"], folder: data.folder)
        grant = created
        return try ocs(row(created))
      }
      if request.httpMethod == "DELETE" {
        grant = nil
        return try ocs([])
      }
      if request.httpMethod == "PUT" {
        guard let current = grant, path.hasSuffix("/shares/\(current.id)"),
          let bytes = request.httpBody,
          let form = String(data: bytes, encoding: .utf8), form.hasPrefix("permissions="),
          let mask = Int(form.dropFirst("permissions=".count)), form == "permissions=\(mask)"
        else { throw CloudError.invalidResponse }
        let updated = InternalSharingGrant(
          id: current.id, recipient: current.recipient, kind: current.kind, mask: mask,
          resource: current.resource, folder: current.folder)
        grant = updated
        return try ocs(row(updated), url: request.url)
      }
      if path.hasSuffix("/capabilities") {
        return try ocs(["capabilities": ["files_sharing": ["api_enabled": true]]])
      }
      if path.hasSuffix("/sharees") {
        func recipient(_ id: String, _ kind: Int) -> [String: Any] {
          ["label": "Synthetic recipient", "value": ["shareWith": id, "shareType": kind]]
        }
        return try ocs([
          "users": [recipient("person", 0), recipient("é", 0), recipient("e\u{301}", 0)],
          "groups": [recipient("person", 1)],
        ])
      }
      if path.hasSuffix("/shares") { return try ocs(grant.map { [row($0)] } ?? []) }
      if request.httpMethod == "PROPFIND" {
        func entry(_ url: URL, id: String, folder: Bool) -> String {
          """
          <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
          <oc:fileid>\(id)</oc:fileid><d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
          <d:getcontentlength>12</d:getcontentlength><d:getetag>&quot;v1&quot;</d:getetag>
          <v:integrity-id/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
          """
        }
        let body = """
          <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
          \(entry(data.space.davRoot, id: data.space.rootItemID, folder: true))
          \(entry(data.item.url, id: data.item.id, folder: data.folder))</d:multistatus>
          """
        return HTTPResponse(status: 207, body: Data(body.utf8))
      }
      guard path.hasSuffix("/drives") else { throw CloudError.invalidResponse }
      return HTTPResponse(
        status: 200,
        body: try JSONSerialization.data(withJSONObject: [
          "value": [
            [
              "id": data.space.id, "name": data.space.name,
              "root": [
                "id": data.space.rootItemID, "webDavUrl": data.space.davRoot.absoluteString,
              ],
            ]
          ]
        ]))
    }

    private func row(_ grant: InternalSharingGrant) -> [String: Any] {
      [
        "id": grant.id, "share_type": grant.kind, "share_with": grant.recipient,
        "share_with_user_type": 0,
        "item_source": grant.resource ?? data.item.id, "permissions": grant.mask,
        "item_type": grant.folder ? "folder" : "file",
      ]
    }
    private func ocs(_ object: Any, url: URL? = nil) throws -> HTTPResponse {
      HTTPResponse(
        status: 200,
        body: try JSONSerialization.data(withJSONObject: [
          "ocs": ["meta": ["statuscode": 100], "data": object]
        ]), url: url)
    }
  }

  @MainActor
  final class InternalSharingHarness {
    let data: FavoritesHostData
    let transport: InternalSharingFixtureTransport
    let context: ItemSharingContext
    let model: InternalSharingController
    var current = true
    var admitted = true
    var refreshes = 0
    var refreshFails = false

    init(folder: Bool = false) throws {
      let data = FavoritesHostData(folder: folder)
      self.data = data
      transport = InternalSharingFixtureTransport(data)
      let store = AppStore()
      store.adoptUITest(
        account: data.account, space: data.space, items: [data.item], sampleMode: false)
      context = try XCTUnwrap(store.sharingContext(for: data.item))
      model = InternalSharingController(context: context)
    }

    func search(_ query: String) async throws -> RecipientSearchPage {
      try await RecipientSearchClient(account: data.cloud, transport: transport).search(
        query: query, for: data.item, in: data.space, credential: .bearer("synthetic-only"))
    }
    func inspection() async throws -> ItemSharingInspection {
      try await ItemSharingClient(account: data.cloud, transport: transport).inspect(
        data.item, in: data.space, credential: .bearer("synthetic-only"))
    }
    func create(_ recipient: ShareRecipient, _ permissions: Int, _ context: RecipientSearchContext)
      async throws -> InternalShareAcknowledgement
    {
      try await InternalSharesClient(
        account: data.cloud, metadataTransport: transport, actionTransport: transport
      ).create(
        recipient, permissions: permissions, context: context, for: data.item, in: data.space,
        credential: .bearer("synthetic-only"))
    }
    func services(
      search: (@MainActor (String) async throws -> RecipientSearchPage)? = nil,
      create: (
        @MainActor (ShareRecipient, Int, RecipientSearchContext) async throws
          -> InternalShareAcknowledgement
      )? = nil,
      refresh: (@MainActor () async -> ItemSharingInspection?)? = nil
    ) -> InternalSharingServices {
      InternalSharingServices(
        current: { self.current },
        canBegin: { self.admitted && !self.model.busy },
        search: search ?? { try await self.search($0) },
        create: create ?? { try await self.create($0, $1, $2) },
        update: {
          try await InternalSharesClient(
            account: self.data.cloud, metadataTransport: self.transport,
            actionTransport: self.transport
          ).updatePermissions(
            $0, permissions: $1, for: self.data.item, in: self.data.space,
            credential: .bearer("synthetic-only"))
        },
        revoke: {
          try await InternalSharesClient(
            account: self.data.cloud, metadataTransport: self.transport,
            actionTransport: self.transport
          ).revoke(
            $0, for: self.data.item, in: self.data.space, credential: .bearer("synthetic-only"))
        },
        refresh: refresh ?? {
          self.refreshes += 1
          guard !self.refreshFails else { return nil }
          do { return try await self.inspection() } catch { return nil }
        })
    }

    func selected(_ key: Data? = nil) async throws {
      model.setQuery("person")
      model.search(using: services())
      await model.drain()
      let page = try XCTUnwrap(model.page)
      let recipient = try XCTUnwrap(page.recipients.first { key == nil || $0.key == key })
      model.select(recipient)
      XCTAssertEqual(model.selection?.key, recipient.key)
    }
  }
#endif
