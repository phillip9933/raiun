import Foundation
import XCTest

@testable import RaiunCore

final class FileBrowsingRequestScopeTests: XCTestCase {
  func testCanonicalGraphPagePreservesRoutingAndCredentials() throws {
    let scope = try FileBrowsingRequestScope(server: XCTUnwrap(URL(string: root)))
    let original = try request("GET", at: "/graph/v1.0/me/drives?$skiptoken=synthetic")
    let restricted = try scope.prepare(original, disallowsCellular: true)
    XCTAssertEqual(restricted.url, original.url)
    XCTAssertEqual(
      restricted.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-credential")
    XCTAssertFalse(restricted.allowsCellularAccess)
    XCTAssertTrue(try scope.prepare(original, disallowsCellular: false).allowsCellularAccess)

    var priorRestriction = original
    priorRestriction.allowsCellularAccess = false
    XCTAssertFalse(
      try scope.prepare(priorRestriction, disallowsCellular: false).allowsCellularAccess)
  }

  func testNestedDAVAStableSameOriginAndDepthOne() throws {
    let scope = try FileBrowsingRequestScope(server: XCTUnwrap(URL(string: root)))
    var original = try request("PROPFIND", at: "/dav/spaces/root$space/nested")
    original.httpBody = Data("synthetic-properties".utf8)
    let restricted = try scope.prepare(original, disallowsCellular: true)
    XCTAssertEqual(restricted.url, original.url)
    XCTAssertEqual(restricted.httpBody, original.httpBody)
    XCTAssertFalse(restricted.allowsCellularAccess)

    original.setValue("0", forHTTPHeaderField: "Depth")
    XCTAssertThrowsError(try scope.prepare(original, disallowsCellular: false))
  }

  func testCredentialBearingRequestsOutsideFilesListingsAreRejected() throws {
    let scope = try FileBrowsingRequestScope(server: XCTUnwrap(URL(string: root)))
    for (method, url) in [
      ("PUT", root + "/dav/spaces/root$space/file"),
      ("GET", root + "/dav/spaces/root$space/file"),
      ("GET", root + "/graph/v1.0/drives"),
      ("GET", root + "/oidc/token"),
      ("PROPFIND", root + "/dav/spaces-other/root$space"),
      ("PROPFIND", root + "/dav/spaces/root$space/test.vault"),
      ("PROPFIND", root + "/dav/spaces/root$space/test?version=synthetic"),
      ("PROPFIND", root + "/dav/spaces/root$space/%252e%252e"),
      ("GET", "https://login.example.test:8443/cloud/graph/v1.0/me/drives"),
      ("GET", "https://cloud.example.test/cloud/graph/v1.0/me/drives"),
      ("GET", "http://cloud.example.test:8443/cloud/graph/v1.0/me/drives"),
      ("GET", "https://user@cloud.example.test:8443/cloud/graph/v1.0/me/drives"),
    ] {
      var original = URLRequest(url: try XCTUnwrap(URL(string: url)))
      original.httpMethod = method
      original.setValue("1", forHTTPHeaderField: "Depth")
      original.setValue("Bearer synthetic-credential", forHTTPHeaderField: "Authorization")
      XCTAssertThrowsError(try scope.prepare(original, disallowsCellular: false), url)
    }
    var overriddenHost = try request("GET", at: "/graph/v1.0/me/drives")
    overriddenHost.setValue("login.example.test", forHTTPHeaderField: "Host")
    XCTAssertThrowsError(try scope.prepare(overriddenHost, disallowsCellular: false))
  }

  func testSelectedDownloadKeepsVersionConditionAndRefusesPathSubstitution() throws {
    let server = try XCTUnwrap(URL(string: root))
    let scope = try FileBrowsingRequestScope(server: server)
    let space = server.appendingPathComponent("dav/spaces/root$space")
    let file = space.appendingPathComponent("notes.txt")
    var original = URLRequest(url: file)
    original.httpMethod = "GET"
    original.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    original.setValue("\"v1\"", forHTTPHeaderField: "If-Match")
    let restricted = try scope.prepareDownload(
      original, expectedFile: file, spaceRoot: space, disallowsCellular: true)
    XCTAssertEqual(restricted.url, file)
    XCTAssertEqual(restricted.value(forHTTPHeaderField: "If-Match"), "\"v1\"")
    XCTAssertFalse(restricted.allowsCellularAccess)

    var wrongFile = original
    wrongFile.url = space.appendingPathComponent("other.txt")
    XCTAssertThrowsError(
      try scope.prepareDownload(
        wrongFile, expectedFile: file, spaceRoot: space, disallowsCellular: false))
    original.setValue("W/\"v1\"", forHTTPHeaderField: "If-Match")
    XCTAssertThrowsError(
      try scope.prepareDownload(
        original, expectedFile: file, spaceRoot: space, disallowsCellular: false))
  }

  func testSearchAllowsOnlyTheDiscoveryAndReadOnlyReportEndpoints() throws {
    let scope = try FileBrowsingRequestScope(server: XCTUnwrap(URL(string: root)))
    let capabilities = try request("GET", at: "/ocs/v1.php/cloud/capabilities?format=json")
    XCTAssertFalse(
      try scope.prepare(capabilities, disallowsCellular: true, purpose: .search)
        .allowsCellularAccess)
    XCTAssertThrowsError(try scope.prepare(capabilities, disallowsCellular: true))
    let altered = try request("GET", at: "/ocs/v1.php/cloud/capabilities?format=json&extra=1")
    XCTAssertThrowsError(try scope.prepare(altered, disallowsCellular: true, purpose: .search))

    var report = try request("REPORT", at: "/remote.php/dav/spaces/")
    report.setValue(nil, forHTTPHeaderField: "Depth")
    report.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    report.httpBody = Data("<oc:search-files/>".utf8)
    let restricted = try scope.prepare(report, disallowsCellular: true, purpose: .search)
    XCTAssertEqual(restricted.httpBody, report.httpBody)
    XCTAssertFalse(restricted.allowsCellularAccess)
    XCTAssertThrowsError(try scope.prepare(report, disallowsCellular: true))
    var hostile = report
    hostile.url = URL(string: "https://login.example.test:8443/cloud/remote.php/dav/spaces/")
    XCTAssertThrowsError(try scope.prepare(hostile, disallowsCellular: true, purpose: .search))
    report.httpMethod = "PATCH"
    XCTAssertThrowsError(try scope.prepare(report, disallowsCellular: true, purpose: .search))
  }

  func testFolderReadsAdmitOnlyAnOrdinaryAncestryAndSubtree() throws {
    let scope = try FileBrowsingRequestScope(server: XCTUnwrap(URL(string: root)))
    let folder = try XCTUnwrap(URL(string: root + "/dav/spaces/team/selected"))
    let purpose = FileBrowsingRequestScope.Purpose.folder(folder)
    for path in ["/dav/spaces/team", "/dav/spaces/team/selected", "/dav/spaces/team/selected/sub"] {
      var listing = try request("PROPFIND", at: path)
      listing.setValue("0", forHTTPHeaderField: "Depth")
      XCTAssertFalse(
        try scope.prepare(listing, disallowsCellular: true, purpose: purpose).allowsCellularAccess)
      listing.setValue("infinity", forHTTPHeaderField: "Depth")
      XCTAssertThrowsError(try scope.prepare(listing, disallowsCellular: false, purpose: purpose))
    }
    for path in [
      "/dav/spaces", "/dav/spaces/team/selected2", "/dav/spaces/team/other",
      "/dav/spaces/team2/selected", "/dav/spaces/team/selected/private.vault",
    ] {
      let listing = try request("PROPFIND", at: path)
      XCTAssertThrowsError(try scope.prepare(listing, disallowsCellular: false, purpose: purpose))
    }
  }

  func testActualThumbnailRequestMatchesTheSelectedPathAndVersionQuery() async throws {
    let account = SearchFixtures.account
    let space = SearchFixtures.space
    let url = space.davRoot.appendingPathComponent("photo.jpg")
    let photo = CloudItem(
      id: "selected-photo", name: "photo.jpg", url: url,
      isFolder: false, size: 4, modifiedAt: nil, etag: "\"a&b\"")
    let exact = try FileThumbnailClient.previewURL(for: photo, in: space, server: account.server)
    let body = Data([1, 2, 3, 4])
    let fixture = SearchFixtureTransport([HTTPResponse(status: 200, body: body)])
    let transport = try CheckingBrowsingFixture(
      server: account.server, purpose: .thumbnail(exact), base: fixture)
    let response = try await FileThumbnailClient(account: account, transport: transport)
      .preview(for: photo, in: space, credential: SearchFixtures.credential)
    XCTAssertEqual(response, body)
    let requests = await fixture.recorded()
    var actual = try XCTUnwrap(requests.first)
    XCTAssertEqual(actual.url, exact)
    XCTAssertFalse(actual.allowsCellularAccess)
    XCTAssertTrue(exact.absoluteString.hasSuffix("&c=a%26b"))
    let scope = try FileBrowsingRequestScope(server: account.server)
    actual.url = URL(string: exact.absoluteString.replacingOccurrences(of: "a%26b", with: "v2"))
    XCTAssertThrowsError(
      try scope.prepare(actual, disallowsCellular: false, purpose: .thumbnail(exact)))
    actual.url = photo.url
    XCTAssertThrowsError(
      try scope.prepare(actual, disallowsCellular: false, purpose: .thumbnail(exact)))
  }

  private let root = "https://cloud.example.test:8443/cloud"

  private func request(_ method: String, at endpoint: String) throws -> URLRequest {
    var request = URLRequest(url: try XCTUnwrap(URL(string: root + endpoint)))
    request.httpMethod = method
    request.setValue("1", forHTTPHeaderField: "Depth")
    request.setValue("Bearer synthetic-credential", forHTTPHeaderField: "Authorization")
    return request
  }
}

struct CheckingBrowsingFixture: HTTPTransport {
  let scope: FileBrowsingRequestScope
  let purpose: FileBrowsingRequestScope.Purpose
  let base: any HTTPTransport

  init(server: URL, purpose: FileBrowsingRequestScope.Purpose, base: any HTTPTransport) throws {
    scope = try FileBrowsingRequestScope(server: server)
    self.purpose = purpose
    self.base = base
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    let restricted = try scope.prepare(request, disallowsCellular: true, purpose: purpose)
    return try await base.send(restricted, maximumResponseBytes: maximumResponseBytes)
  }
}
