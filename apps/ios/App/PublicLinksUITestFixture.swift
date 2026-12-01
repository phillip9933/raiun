#if DEBUG
  import Foundation
  import RaiunCore

  // DEV-LIMIT(IOS-012): Paired Debug flags only; real clients/parsers over one
  // process-local actor. No socket, credential lookup, persisted grants or fallback.
  enum PublicLinksUITestFixture {
    static var enabled: Bool {
      let arguments = ProcessInfo.processInfo.arguments
      return arguments.contains("--ui-testing") && arguments.contains("--ui-public-links")
    }

    static let credential = AccessCredential.bearer("raiun-public-links-ui-fixture-only")
    static let expectedCreatedName = "Review copy"
    static let expectedCreatedPassword = "Native fixture password!"
    private static let transport = PublicLinksUITestTransport()

    static func allowsDraftProbe(
      arguments: [String] = ProcessInfo.processInfo.arguments,
      account: SavedAccount, space: CloudSpace, item: CloudItem
    ) -> Bool {
      arguments.contains("--ui-testing") && arguments.contains("--ui-public-links")
        && arguments.contains("--ui-public-link-draft-probe")
        && account == UITestFiles.account && space == UITestFiles.space
        && item == UITestFiles.items[2]
    }

    static func client(account: SavedAccount) throws -> PublicLinksClient {
      PublicLinksClient(
        account: try admitted(account), metadataTransport: transport, actionTransport: transport)
    }

    static func inspect(account: SavedAccount, item: CloudItem, space: CloudSpace) async throws
      -> ItemSharingInspection
    {
      let cloud = try admitted(account)
      guard space == UITestFiles.space, item == UITestFiles.items[2] else {
        throw CloudError.invalidEndpoint
      }
      return try await ItemSharingClient(account: cloud, transport: transport)
        .inspect(item, in: space, credential: credential)
    }

    private static func admitted(_ account: SavedAccount) throws -> CloudAccount {
      guard enabled, account == UITestFiles.account else { throw AccountSharingError.sampleAccount }
      return CloudAccount(id: account.id, server: account.server, displayName: account.displayName)
    }
  }

  // DEV-LIMIT(IOS-012): Internal Debug diagnostic writer for isolated file tests.
  // Evidence cannot change fixture request admission/results.
  struct PublicLinksUITestTrace {
    enum Stage: String {
      case sessionStarted
      case createReceived, createRejectedRepeated, createRejectedContentType
      case createRejectedMalformedForm, createRejectedFields, createRejectedPassword, createAccepted
      case revokeReceived, revokeRejected, revokeAccepted
    }

    private var events: [String] = []

    init() {}

    mutating func append(_ event: Stage, to trace: URL) throws {
      if events.isEmpty {
        // A new process restores only fixed diagnostic stages from earlier runs.
        events = restoredEvents(from: trace)
      }
      events.append(event.rawValue)
      if events.count > 256 { events.removeFirst(events.count - 256) }
      let bytes = try JSONSerialization.data(withJSONObject: [
        "marker": "RaiunPublicLinksUITestTransport-v1", "events": events,
      ])
      guard bytes.count <= 16_384 else { return }
      try bytes.write(to: trace, options: .atomic)
    }

    // Missing, malformed or unsafe old evidence is discarded for diagnostics
    // only. It is never used as request state or returned server metadata.
    private func restoredEvents(from trace: URL) -> [String] {
      do {
        let attributes = try FileManager.default.attributesOfItem(atPath: trace.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
          let length = (attributes[.size] as? NSNumber)?.intValue,
          (1...16_384).contains(length)
        else { return [] }
        let file = try FileHandle(forReadingFrom: trace)
        defer { try? file.close() }
        guard let bytes = try file.read(upToCount: 16_385), bytes.count == length,
          let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
          Set(object.keys) == ["marker", "events"],
          object["marker"] as? String == "RaiunPublicLinksUITestTransport-v1",
          let events = object["events"] as? [String], (1...256).contains(events.count),
          events.allSatisfy({ Stage(rawValue: $0) != nil })
        else { return [] }
        return events
      } catch { return [] }
    }
  }

  private actor PublicLinksUITestTransport: HTTPTransport {
    private var created = false
    private var createdOnce = false
    private var requestCount = 0
    private let route = "ocs/v2.php/apps/files_sharing/api/v1/shares"
    private var diagnosticTrace = PublicLinksUITestTrace()
    private typealias Diagnostic = PublicLinksUITestTrace.Stage

    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      try Task.checkCancellation()
      guard PublicLinksUITestFixture.enabled, requestCount < 128,
        (1...16 * 1_024 * 1_024).contains(maximumResponseBytes), let url = request.url,
        request.httpBodyStream == nil,
        request.value(forHTTPHeaderField: "Authorization")
          == "Bearer raiun-public-links-ui-fixture-only",
        request.value(forHTTPHeaderField: "Cache-Control") == "no-store"
      else { throw CloudError.invalidEndpoint }
      if requestCount == 0 { diagnostic(.sessionStarted) }
      requestCount += 1
      let server = UITestFiles.server
      let body: Data
      var status = 200
      switch (request.httpMethod, url.absoluteString) {
      case (
        "GET",
        server.appendingPathComponent("ocs/v1.php/cloud/capabilities").absoluteString
          + "?format=json"
      ):
        guard request.httpBody == nil else { throw CloudError.invalidResponse }
        body = try ocs([
          "capabilities": [
            "files_sharing": [
              "api_enabled": true,
              "public": [
                "enabled": true, "password": ["enforced": false],
                "expire_date": ["enabled": true],
              ],
            ]
          ]
        ])
      case ("GET", server.appendingPathComponent("graph/v1.0/me/drives").absoluteString):
        guard request.httpBody == nil else { throw CloudError.invalidResponse }
        let space = UITestFiles.space
        body = try JSONSerialization.data(withJSONObject: [
          "value": [
            [
              "id": space.id, "name": space.name,
              "root": ["id": space.rootItemID, "webDavUrl": space.davRoot.absoluteString],
            ]
          ]
        ])
      case ("PROPFIND", UITestFiles.space.davRoot.absoluteString):
        guard request.value(forHTTPHeaderField: "Depth") == "1",
          let requestBody = request.httpBody, !requestBody.isEmpty, requestBody.count <= 32_768
        else { throw CloudError.invalidResponse }
        let space = UITestFiles.space
        let root = CloudItem(
          id: space.rootItemID, name: space.name, url: space.davRoot,
          isFolder: true, size: nil, modifiedAt: nil, etag: nil)
        body = Data(
          ("<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:v=\"ocrclone\">"
            + ([root] + UITestFiles.items).map(row).joined() + "</d:multistatus>").utf8)
        status = 207
      case (
        "GET",
        server.appendingPathComponent(route).absoluteString + "?format=json&space=project-plan"
      ):
        guard request.httpBody == nil else { throw CloudError.invalidResponse }
        body = try ocs(shares())
      case ("POST", server.appendingPathComponent(route).absoluteString + "?format=json"):
        diagnostic(.createReceived)
        guard !createdOnce else {
          diagnostic(.createRejectedRepeated)
          throw CloudError.invalidResponse
        }
        guard
          request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded"
        else {
          diagnostic(.createRejectedContentType)
          throw CloudError.invalidResponse
        }
        let submitted: [String: String]
        do { submitted = try fields(request.httpBody) } catch {
          diagnostic(.createRejectedMalformedForm)
          throw CloudError.invalidResponse
        }
        guard Set(submitted.keys) == ["space", "shareType", "permissions", "name", "password"],
          submitted["space"] == "project-plan", submitted["shareType"] == "3",
          submitted["permissions"] == "1",
          submitted["name"] == PublicLinksUITestFixture.expectedCreatedName
        else {
          diagnostic(.createRejectedFields)
          throw CloudError.invalidResponse
        }
        guard submitted["password"] == PublicLinksUITestFixture.expectedCreatedPassword else {
          diagnostic(.createRejectedPassword)
          throw CloudError.invalidResponse
        }
        created = true
        createdOnce = true
        body = try ocs(createdShare())
        diagnostic(.createAccepted)
      case (
        "DELETE",
        server.appendingPathComponent(route + "/ui-created-link").absoluteString + "?format=json"
      ):
        diagnostic(.revokeReceived)
        guard created, request.httpBody == nil else {
          diagnostic(.revokeRejected)
          throw CloudError.invalidResponse
        }
        created = false
        body = try ocs([] as [String])
        diagnostic(.revokeAccepted)
      default: throw CloudError.invalidEndpoint
      }
      try Task.checkCancellation()
      guard body.count <= min(maximumResponseBytes, 64 * 1_024) else {
        throw CloudError.responseTooLarge
      }
      return HTTPResponse(status: status, body: body)
    }

    // DEV-LIMIT(IOS-012): Fixed stage names only; never record submitted text,
    // credentials, URLs, identifiers, password lengths or response bodies.
    private func diagnostic(_ event: Diagnostic) {
      guard PublicLinksUITestFixture.enabled else { return }
      print("RaiunPublicLinksUITestTransport-v1 stage=\(event.rawValue)")
      do {
        guard
          let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let trace = directory.appendingPathComponent("PublicLinksUITestTrace.json")
        try diagnosticTrace.append(event, to: trace)
      } catch {
        print("RaiunPublicLinksUITestTransport-v1 trace-write-failed")
      }
    }

    private func shares() -> [[String: Any]] {
      let unrelated: [String: Any] = [
        "id": "ui-unrelated-link", "share_type": 3, "item_source": "other-resource",
        "item_type": "file", "permissions": 1, "name": "Existing team link",
      ]
      return created ? [unrelated, createdShare()] : [unrelated]
    }

    private func createdShare() -> [String: Any] {
      [
        "id": "ui-created-link", "share_type": 3, "item_source": "project-plan",
        "item_type": "file", "permissions": 1, "name": "Review copy",
        "url": "https://public.example.invalid/s/ui-synthetic-link",
      ]
    }

    private func ocs(_ value: Any) throws -> Data {
      try JSONSerialization.data(withJSONObject: [
        "ocs": ["meta": ["statuscode": 100], "data": value],
        "synthetic_mode": "RaiunPublicLinksUITestTransport-v1",
      ])
    }

    private func fields(_ data: Data?) throws -> [String: String] {
      guard let data, data.count <= 8_192, let source = String(data: data, encoding: .utf8),
        !source.isEmpty
      else { throw CloudError.invalidResponse }
      var result: [String: String] = [:]
      for field in source.split(separator: "&", omittingEmptySubsequences: false) {
        let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard pair.count == 2,
          let key = String(pair[0]).replacingOccurrences(of: "+", with: " ")
            .removingPercentEncoding,
          let value = String(pair[1]).replacingOccurrences(of: "+", with: " ")
            .removingPercentEncoding,
          result.updateValue(value, forKey: key) == nil
        else { throw CloudError.invalidResponse }
      }
      return result
    }

    private func row(_ item: CloudItem) -> String {
      let collection = item.isFolder ? "<d:collection/>" : ""
      let size = item.size.map { "<d:getcontentlength>\($0)</d:getcontentlength>" } ?? ""
      let etag = item.etag.map { "<d:getetag>\(escape($0))</d:getetag>" } ?? ""
      return """
        <d:response><d:href>\(escape(item.url.absoluteString))</d:href><d:propstat><d:prop><oc:fileid>\(escape(item.id))</oc:fileid><oc:name>\(escape(item.name))</oc:name><d:resourcetype>\(collection)</d:resourcetype><d:getcontenttype>\(item.isFolder ? "httpd/unix-directory" : "application/octet-stream")</d:getcontenttype><v:integrity-id/>\(size)\(etag)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
    }

    private func escape(_ value: String) -> String {
      value.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&apos;")
    }
  }
#endif
