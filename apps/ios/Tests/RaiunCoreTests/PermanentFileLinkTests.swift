import Foundation
import XCTest

@testable import RaiunCore

final class PermanentFileLinkTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test:8443/cloud")!
  private let id = "storage$space!file-1"
  private let version = "\"fixture-v3\""

  private var parent: URL {
    server.appendingPathComponent("dav/spaces/storage$space/Documents")
  }

  private var expectedLink: String { "\(server.absoluteString)/f/\(id)" }

  func testPastedLinkMatchesOneCurrentItemByExactDecodedID() throws {
    let encodedLink = expectedLink.replacingOccurrences(of: "!", with: "%21")
    let selected = try PermanentFileLinkClient.candidate(
      for: "  \(encodedLink)\n", server: server, items: [item(id: "other"), item()])
    XCTAssertEqual(selected, item())

    let composed = item(id: "\u{00e9}")
    let decomposed = item(id: "e\u{0301}", isFolder: true)
    let selectedFolder = try PermanentFileLinkClient.candidate(
      for: "\(server.absoluteString)/f/e%CC%81", server: server, items: [composed, decomposed])
    XCTAssertTrue(selectedFolder.isFolder)
    XCTAssertEqual(Array(selectedFolder.id.utf8), Array(decomposed.id.utf8))
  }

  func testMissingAndAmbiguousIDsFailBeforeOrdinaryBoundaryChecks() throws {
    let encrypted = item(name: "Vault", encrypted: true)
    for candidates in [
      [item(id: "other")], [item(), encrypted], [encrypted, item()], [item(), item()],
    ] {
      XCTAssertThrowsError(
        try PermanentFileLinkClient.candidate(for: expectedLink, server: server, items: candidates)
      ) { XCTAssertEqual($0 as? CloudError, .preconditionRequired) }
    }
    for item in [
      encrypted, item(name: "archive.vault"),
      item(url: parent.appendingPathComponent("Nested.vault/Example.txt")),
    ] {
      XCTAssertThrowsError(
        try PermanentFileLinkClient.candidate(for: expectedLink, server: server, items: [item])
      ) { XCTAssertEqual($0 as? CloudError, .vaultUnsupported) }
    }
  }

  func testPastedLinkRejectsUnsafeShapesAndEnforcesInputLimitBeforeTrimming() throws {
    let atLimit =
      String(repeating: "\u{2003}", count: 4_096 - expectedLink.utf16.count) + expectedLink
    XCTAssertEqual(
      try PermanentFileLinkClient.candidate(for: atLimit, server: server, items: [item()]), item())
    for value in [
      "", " " + atLimit, "http://cloud.example.test:8443/cloud/f/\(id)",
      "https://other.example.test:8443/cloud/f/\(id)", "https://cloud.example.test/cloud/f/\(id)",
      "https://alice@cloud.example.test:8443/cloud/f/\(id)",
      "https://cloud.example.test:8443/f/\(id)",
      expectedLink + "?grant=fixture", expectedLink + "#fragment", expectedLink + "/",
      "\(server.absoluteString)/f/%2e%2e", "\(server.absoluteString)/f/%252f", "/cloud/f/\(id)",
    ] {
      XCTAssertThrowsError(
        try PermanentFileLinkClient.candidate(for: value, server: server, items: [item()])
      ) { XCTAssertEqual($0 as? CloudError, .invalidEndpoint) }
    }
  }

  func testReturnedLinkMatchesTheExactTrimmedPasteWithoutNormalizing() async throws {
    let encodedLink = expectedLink.replacingOccurrences(of: "!", with: "%21")
    let verified = try await retrieve(xml: xml(link: encodedLink))
    XCTAssertTrue(verified.matches(input: "\t\(encodedLink)\r\n"))
    XCTAssertFalse(verified.matches(input: expectedLink))
    XCTAssertFalse(
      verified.matches(
        input: encodedLink.replacingOccurrences(of: "cloud.example", with: "Cloud.example")))
    XCTAssertFalse(verified.matches(input: String(repeating: " ", count: 4_096) + encodedLink))
  }

  func testCopiesOnlyServerPropertyFromOneScopedBoundedRead() async throws {
    let item = item()
    let encodedLink = expectedLink.replacingOccurrences(of: "!", with: "%21")
    let transport = PermanentLinkFixtureTransport(response(xml(link: encodedLink), item: item))
    let admission = PermanentLinkFixtureAdmission()
    let link = try await retrieve(item, transport: transport) { try await admission.check() }

    XCTAssertEqual(link.urlForUserAction().absoluteString, encodedLink)
    let requests = await transport.requests
    let bounds = await transport.bounds
    let checks = await admission.checks
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(bounds, [65_536])
    XCTAssertEqual(checks, 2)
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(request.url, item.url)
    XCTAssertEqual(request.httpMethod, "PROPFIND")
    XCTAssertFalse(request.httpShouldHandleCookies)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Depth"), "0")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-only")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
    for property in [
      "<d:resourcetype/>", "<d:getetag/>", "<d:getcontenttype/>", "<oc:fileid/>",
      "<oc:id/>", "<oc:privatelink/>", "<v:integrity-id/>",
    ] {
      XCTAssertTrue(body.contains(property))
    }
  }

  func testFolderAllowsOneTrailingSlashInDAVHrefWithoutAFileETag() async throws {
    let folder = item(name: "Folder", isFolder: true, etag: nil)
    let transport = PermanentLinkFixtureTransport(
      response(xml(href: folder.url.path + "/", type: "<d:collection/>", tag: ""), item: folder))
    let link = try await retrieve(folder, transport: transport, in: space(isPersonal: false))
    XCTAssertEqual(link.urlForUserAction().absoluteString, expectedLink)
  }

  func testBadLocalTargetsAndLostAdmissionSendNothing() async throws {
    let transport = PermanentLinkFixtureTransport(response(xml(), item: item()))
    await rejects(.preconditionRequired) {
      try await self.retrieve(self.item(etag: "W/\"old\""), transport: transport)
    }
    await rejects(.vaultUnsupported) {
      try await self.retrieve(self.item(name: "secret.vault"), transport: transport)
    }
    await rejects(.vaultUnsupported) {
      try await self.retrieve(self.item(encrypted: true), transport: transport)
    }
    await rejects(.invalidResponse) {
      try await self.retrieve(self.item(id: "opaque%2Fstuff"), transport: transport)
    }
    await rejects(.invalidEndpoint) {
      try await self.retrieve(
        self.item(), transport: transport,
        in: CloudSpace(
          id: "space", name: "Shared", davRoot: self.space().davRoot, rootItemID: "root"))
    }
    await rejects(.invalidEndpoint) {
      try await self.retrieve(
        self.item(url: URL(string: "https://foreign.example.test:8443" + self.item().url.path)!),
        transport: transport)
    }
    await rejects(.invalidResponse) {
      try await self.retrieve(
        self.item(url: self.parent.appendingPathComponent("Other/Example.txt")),
        transport: transport)
    }
    let expired = PermanentLinkFixtureAdmission(rejectAt: 1)
    do {
      _ = try await retrieve(item(), transport: transport) { try await expired.check() }
      XCTFail("Expired admission started a request")
    } catch is CancellationError {}
    let requests = await transport.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testReturnedURLCannotLeaveTheConfiguredInstallationOrCarryAGrant() async throws {
    for candidate in [
      "http://cloud.example.test:8443/cloud/f/\(id)",
      "https://other.example.test:8443/cloud/f/\(id)",
      "https://cloud.example.test/cloud/f/\(id)", "https://cloud.example.test:8443/f/\(id)",
      "https://alice@cloud.example.test:8443/cloud/f/\(id)", expectedLink + "?token=fixture",
      expectedLink + "#fragment", expectedLink + "/", "\(server.absoluteString)/f/other",
      "\(server.absoluteString)/f/%2e%2e/f/\(id)", "\(server.absoluteString)/f/\(id)%252Fother",
      "\(server.absoluteString)/%66/\(id)", "/cloud/f/\(id)",
    ] {
      await rejects(.invalidEndpoint) { try await self.retrieve(xml: self.xml(link: candidate)) }
    }
  }

  func testMetadataMustBeUniqueAndProveExactOrdinaryResourceAndVersion() async throws {
    let baseline = xml()
    let fileID = "<oc:fileid>\(id)</oc:fileid>"
    let property = "<oc:privatelink>\(expectedLink)</oc:privatelink>"
    let deniedLink = baseline.replacingOccurrences(of: property, with: "")
      .replacingOccurrences(
        of: "<v:integrity-id/>", with: "<v:integrity-id/><oc:privatelink/>")
    for rejected in [
      baseline.replacingOccurrences(of: fileID, with: ""),
      baseline.replacingOccurrences(of: property, with: ""),
      baseline.replacingOccurrences(of: property, with: property + property),
      baseline.replacingOccurrences(of: property, with: "<other>\(property)</other>"),
      baseline.replacingOccurrences(
        of: property, with: "<oc:privatelink><d:href/></oc:privatelink>"),
      baseline.replacingOccurrences(of: fileID, with: fileID + fileID),
      baseline.replacingOccurrences(of: "<v:integrity-id/>", with: ""),
      baseline.replacingOccurrences(
        of: "<d:getcontenttype>text/plain</d:getcontenttype>", with: ""),
      baseline.replacingOccurrences(of: "200 OK", with: "403 Forbidden"),
      baseline.replacingOccurrences(of: "</d:multistatus>", with: "<d:response/></d:multistatus>"),
      baseline.replacingOccurrences(of: "encoding=\"utf-8\"", with: "encoding=\"iso-8859-1\""),
      "<!DOCTYPE x [<!ENTITY secret SYSTEM \"file:///fixture\">]>" + baseline,
      deniedLink,
    ] {
      do {
        _ = try await retrieve(xml: rejected)
        XCTFail("Malformed metadata produced a URL")
      } catch {
        XCTAssertNotNil(error as? CloudError)
      }
    }
    await rejects(.preconditionRequired) {
      try await self.retrieve(xml: self.xml(href: self.parent.path + "/Replacement.txt"))
    }
    await rejects(.preconditionRequired) {
      try await self.retrieve(xml: self.xml(type: "<d:collection/>"))
    }
    await rejects(.preconditionRequired) {
      try await self.retrieve(xml: self.xml(tag: "<d:getetag>\"changed\"</d:getetag>"))
    }
    await rejects(.preconditionRequired) {
      try await self.retrieve(
        xml: baseline.replacingOccurrences(of: fileID, with: fileID + "<oc:id>other</oc:id>"))
    }
    await rejects(.vaultUnsupported) {
      try await self.retrieve(xml: self.xml(contentType: "Application/Vnd.OpenCloud.Vault; a=b"))
    }
    await rejects(.vaultUnsupported) {
      try await self.retrieve(xml: self.xml(integrity: "<v:integrity-id>fixture</v:integrity-id>"))
    }
  }

  func testRedirectPartialOversizedAndExpiredResponseNeverReturnsALink() async throws {
    for status in [204, 206, 302, 401, 403, 404, 405, 501] {
      let fixture = HTTPResponse(status: status, body: Data(xml().utf8), url: item().url)
      await rejects(.http(status)) {
        try await self.retrieve(self.item(), transport: PermanentLinkFixtureTransport(fixture))
      }
    }
    for fixture in [
      HTTPResponse(status: 207, body: Data(xml().utf8)),
      HTTPResponse(status: 207, body: Data(xml().utf8), url: parent),
      HTTPResponse(
        status: 207, body: Data(xml().utf8), contentRange: "bytes 0-1/2", url: item().url),
    ] {
      await rejects(.invalidResponse) {
        try await self.retrieve(self.item(), transport: PermanentLinkFixtureTransport(fixture))
      }
    }
    await rejects(.responseTooLarge) {
      let payload = self.response(String(repeating: " ", count: 65_537), item: self.item())
      return try await self.retrieve(self.item(), transport: PermanentLinkFixtureTransport(payload))
    }
    let expired = PermanentLinkFixtureAdmission(rejectAt: 2)
    let transport = PermanentLinkFixtureTransport(response(xml(), item: item()))
    do {
      _ = try await retrieve(item(), transport: transport) { try await expired.check() }
      XCTFail("An expired response was returned")
    } catch is CancellationError {}
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 1)
  }

  private func rejects(
    _ expected: CloudError, _ operation: () async throws -> PermanentFileLink,
    file: StaticString = #filePath, line: UInt = #line
  ) async {
    do {
      _ = try await operation()
      XCTFail("A prohibited permanent link was accepted", file: file, line: line)
    } catch {
      XCTAssertEqual(error as? CloudError, expected, file: file, line: line)
    }
  }

  private func retrieve(xml: String) async throws -> PermanentFileLink {
    try await retrieve(
      item(), transport: PermanentLinkFixtureTransport(response(xml, item: item())))
  }

  private func retrieve(
    _ item: CloudItem, transport: PermanentLinkFixtureTransport, in space: CloudSpace? = nil,
    requireCurrent: @Sendable () async throws -> Void = {}
  ) async throws -> PermanentFileLink {
    let account = CloudAccount(id: "fixture", server: server, displayName: "Fixture")
    return try await PermanentFileLinkClient(account: account, transport: transport).retrieve(
      for: item, parent: parent, in: space ?? self.space(), credential: .bearer("fixture-only"),
      requireCurrent: requireCurrent)
  }

  private func item(
    name: String = "Example.txt", id: String? = nil, url: URL? = nil, isFolder: Bool = false,
    etag: String? = "\"fixture-v3\"", encrypted: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: id ?? self.id, name: name, url: url ?? parent.appendingPathComponent(name),
      isFolder: isFolder, size: isFolder ? nil : 12, modifiedAt: nil, etag: etag,
      isEncryptedBoundary: encrypted)
  }

  private func space(isPersonal: Bool = true) -> CloudSpace {
    CloudSpace(
      id: "storage$space", name: "Space",
      davRoot: server.appendingPathComponent("dav/spaces/storage$space"),
      rootItemID: "root", isProject: !isPersonal, isPersonal: isPersonal)
  }

  private func response(_ xml: String, item: CloudItem) -> HTTPResponse {
    HTTPResponse(status: 207, body: Data(xml.utf8), url: item.url)
  }

  private func xml(
    href: String? = nil, link: String? = nil, type: String = "",
    tag: String? = nil, contentType: String = "text/plain", integrity: String = "<v:integrity-id/>"
  ) -> String {
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      <d:response><d:href>\(href ?? item().url.path)</d:href>
        <d:propstat><d:prop>
          <d:resourcetype>\(type)</d:resourcetype><d:getcontenttype>\(contentType)</d:getcontenttype>
          <oc:fileid>\(id)</oc:fileid>\(tag ?? "<d:getetag>\(version)</d:getetag>")
          <oc:privatelink>\(link ?? expectedLink)</oc:privatelink>
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
        <d:propstat><d:prop>\(integrity)</d:prop><d:status>HTTP/1.1 \(
          integrity == "<v:integrity-id/>" ? "404 Not Found" : "200 OK")</d:status></d:propstat>
      </d:response>
    </d:multistatus>
    """
  }
}

private actor PermanentLinkFixtureTransport: HTTPTransport {
  private let response: HTTPResponse
  private(set) var requests: [URLRequest] = []
  private(set) var bounds: [Int] = []

  init(_ response: HTTPResponse) { self.response = response }

  func send(_ request: URLRequest, maximumResponseBytes: Int) -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    return response
  }
}

private actor PermanentLinkFixtureAdmission {
  let rejectAt: Int?
  private(set) var checks = 0

  init(rejectAt: Int? = nil) { self.rejectAt = rejectAt }

  func check() throws {
    checks += 1
    if checks == rejectAt { throw CancellationError() }
  }
}
