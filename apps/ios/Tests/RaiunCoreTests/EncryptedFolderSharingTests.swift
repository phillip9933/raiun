import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class EncryptedFolderSharingTests: XCTestCase {
  func testOnlyAnExactInternalUserReceivesViewAccessAndRevokeRefreshes() async throws {
    let fixture = FolderShareFixture()
    let search = try await fixture.search()
    XCTAssertEqual(search.recipients.map(\.id), ["internal"])
    let recipient = try XCTUnwrap(search.recipients.first)
    let grants = try await fixture.client.grant(
      recipient, from: search, credential: fixture.credential, requireCurrent: {})
    XCTAssertEqual(grants.map(\.id), ["direct"])
    XCTAssertEqual(grants.first?.permissions, .recognizedBits(1))
    let confirmed = try XCTUnwrap(grants.first)
    let after = try await fixture.client.revoke(
      confirmed, credential: fixture.credential, requireCurrent: {})
    XCTAssertTrue(after.isEmpty)
    let requests = await fixture.remote.requests
    let writes = requests.filter { $0.httpMethod == "POST" || $0.httpMethod == "DELETE" }
    XCTAssertEqual(writes.map(\.httpMethod), ["POST", "DELETE"])
    XCTAssertEqual(writes.last?.url?.lastPathComponent, "direct")
    let post = try XCTUnwrap(writes.first?.httpBody)
    XCTAssertEqual(
      String(data: post, encoding: .utf8),
      "permissions=1&shareType=0&shareWith=internal&space=provider%24space%21vault")
    let beforePost = requests.prefix { $0.httpMethod != "POST" }
    XCTAssertEqual(beforePost.last?.url, FolderShareFixture.target)
    XCTAssertTrue(requests.last?.url == FolderShareFixture.target)
  }

  func testRefusesChangedMemberOrRootProofBeforeGrant() async throws {
    for mode in [FolderShareFixture.Mode.changedMember, .changedRoot] {
      let fixture = FolderShareFixture(mode)
      let page = try await fixture.search()
      let recipient = try XCTUnwrap(page.recipients.first)
      do {
        _ = try await fixture.client.grant(
          recipient, from: page, credential: fixture.credential, requireCurrent: {})
        XCTFail("The invalidated recipient or root should block grant")
      } catch {}
      let requests = await fixture.remote.requests
      XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
    }
  }

  func testDoesNotExposeCompetingResourceAliases() async throws {
    let fixture = FolderShareFixture(.conflictingSource)
    do {
      _ = try await fixture.client.list(credential: fixture.credential, requireCurrent: {})
      XCTFail("A conflicting resource ID reached the root inventory")
    } catch let error as CloudError {
      XCTAssertEqual(error, .invalidResponse)
    }
    let requests = await fixture.remote.requests
    XCTAssertFalse(requests.contains { $0.httpMethod == "DELETE" || $0.httpMethod == "POST" })
  }

  func testLostAcknowledgementDoesNotRetryOrRevokeTheAttempt() async throws {
    let fixture = FolderShareFixture(.lostReply)
    let page = try await fixture.search()
    let recipient = try XCTUnwrap(page.recipients.first)
    do {
      _ = try await fixture.client.grant(
        recipient, from: page, credential: fixture.credential, requireCurrent: {})
      XCTFail("A lost write reply should be uncertain")
    } catch let error as InternalShareError {
      XCTAssertEqual(error, .outcomeUncertain)
    }
    let requests = await fixture.remote.requests
    XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 1)
    XCTAssertFalse(requests.contains { $0.httpMethod == "DELETE" })
  }
}

private struct FolderShareFixture {
  enum Mode: Sendable, Equatable {
    case standard, changedMember, changedRoot, conflictingSource, lostReply
  }

  static let server = URL(string: "https://synthetic.example")!
  static let root = server.appendingPathComponent("dav/spaces/provider$space")
  static let target = root.appendingPathComponent("Private.vault")
  static let id = "provider$space!vault"
  static let proof =
    "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"

  let remote: Script
  let client: EncryptedFolderSharingClient
  let credential = AccessCredential.bearer("fixture")

  init(_ mode: Mode = .standard) {
    remote = Script(mode)
    client = EncryptedFolderSharingClient(
      account: CloudAccount(id: "fixture", server: Self.server, displayName: "Synthetic"),
      locator: EncryptedFolderLocator(
        accountID: "fixture", server: Self.server,
        space: CloudSpace(
          id: "provider$space", name: "Personal", davRoot: Self.root,
          rootItemID: "provider$space", isPersonal: true),
        parent: Self.root, parentID: "provider$space", target: Self.target, targetID: Self.id),
      verifiedProof: Data(Self.proof.utf8), metadataTransport: remote, actionTransport: remote)
  }

  func search() async throws -> RecipientSearchPage {
    try await client.search(query: "internal", credential: credential, requireCurrent: {})
  }

  actor Script: HTTPTransport {
    let mode: Mode
    private(set) var requests: [URLRequest] = []
    private var didGrant = false
    private var searches = 0

    init(_ mode: Mode) { self.mode = mode }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
      requests.append(request)
      guard let url = request.url, url.host == "synthetic.example" else {
        throw CloudError.invalidEndpoint
      }
      switch (request.httpMethod, url.path) {
      case ("GET", "/graph/v1.0/me/drives"):
        return response(
          url, 200,
          """
          {"value":[{"id":"provider$space","name":"Personal","driveType":"personal","root":{"id":"provider$space","webDavUrl":"\(root.absoluteString)"}}]}
          """)
      case ("PROPFIND", root.path):
        return dav(url, id: "provider$space!space")
      case ("PROPFIND", target.path):
        let token = mode == .changedRoot && searches >= 2 ? "invalid" : proof
        return dav(url, id: id, marker: "<v:integrity-id>\(token)</v:integrity-id>")
      case ("GET", "/ocs/v1.php/cloud/capabilities"):
        return response(url, 200, ocs(#"{"capabilities":{"files_sharing":{"api_enabled":true}}}"#))
      case ("GET", "/ocs/v2.php/apps/files_sharing/api/v1/sharees"):
        searches += 1
        let memberType = mode == .changedMember && searches >= 2 ? 1 : 0
        return response(
          url, 200,
          ocs(
            """
            {"users":[{"label":"Internal Person","value":{"shareWith":"internal","shareType":0,"userType":\(memberType)}},
            {"label":"Guest","value":{"shareWith":"guest","shareType":0,"userType":1}},
            {"label":"Unknown","value":{"shareWith":"unknown","shareType":0}}],
            "groups":[{"label":"Group","value":{"shareWith":"group","shareType":1,"userType":0}}]}
            """))
      case ("GET", "/ocs/v2.php/apps/files_sharing/api/v1/shares"):
        guard
          URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(
            URLQueryItem(name: "space", value: id)) == true
        else { throw CloudError.invalidEndpoint }
        var rows = [
          grant(id: "guest", recipient: "guest", userType: 1),
          grant(id: "other", recipient: "other", userType: 0, resource: "provider$space!other"),
          #"{"id":"public","share_type":3,"item_type":"folder"}"#,
        ]
        if didGrant { rows.append(grant(id: "direct", recipient: "internal", userType: 0)) }
        if mode == .conflictingSource {
          rows.append(
            grant(id: "wrong", recipient: "wrong", userType: 0, alias: "provider$space!other"))
        }
        return response(url, 200, ocs("[\(rows.joined(separator: ","))]"))
      case ("POST", "/ocs/v2.php/apps/files_sharing/api/v1/shares"):
        didGrant = true
        if mode == .lostReply { throw CloudError.network }
        return response(url, 200, ocs(grant(id: "direct", recipient: "internal", userType: 0)))
      case ("DELETE", "/ocs/v2.php/apps/files_sharing/api/v1/shares/direct"):
        didGrant = false
        return response(url, 200, ocs("[]"))
      default:
        throw CloudError.invalidEndpoint
      }
    }

    private func response(_ url: URL, _ status: Int, _ body: String) -> HTTPResponse {
      HTTPResponse(status: status, body: Data(body.utf8), url: url)
    }

    private func ocs(_ payload: String) -> String {
      "{\"ocs\":{\"meta\":{\"statuscode\":100,\"status\":\"ok\"},\"data\":\(payload)}}"
    }

    private func grant(
      id: String, recipient: String, userType: Int, resource: String = FolderShareFixture.id,
      alias: String? = nil
    )
      -> String
    {
      """
      {"id":"\(id)","item_type":"folder","item_source":"\(resource)","file_source":"\(alias ?? resource)",
      "share_type":0,"share_with":"\(recipient)","share_with_user_type":\(userType),"permissions":1}
      """
    }

    private func dav(_ url: URL, id: String, marker: String? = nil) -> HTTPResponse {
      let missing =
        marker == nil
        ? """
        <d:propstat><d:prop><v:integrity-id/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
        """ : ""
      return response(
        url, 207,
        """
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
        <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>
        <d:getcontenttype>httpd/unix-directory</d:getcontenttype><oc:fileid>\(id)</oc:fileid><oc:id>\(id)</oc:id><oc:name>\(url.lastPathComponent)</oc:name>\(marker ?? "")
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>\(missing)</d:response></d:multistatus>
        """)
    }
  }
}
