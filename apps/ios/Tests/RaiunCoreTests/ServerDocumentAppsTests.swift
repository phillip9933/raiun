import Foundation
import XCTest

@testable import RaiunCore

final class ServerDocumentAppsTests: XCTestCase {
  private typealias Fixture = FileVersionsFixtures

  func testRegistryIsCredentialFreeAndBrowserGrantUsesFreshOrdinaryFile() async throws {
    let transport = SearchFixtureTransport(
      [Self.capability(), Self.registry(), Self.capability(), Self.registry()]
        + Self.itemAdmission()
        + [SearchFixtures.json(#"{"uri":"/install/web/?file_id=storage%21node%26A#/open"}"#)])
    let client = ServerDocumentAppsClient(account: Fixture.account, transport: transport)
    let captured = try await client.list(
      for: Fixture.item(), in: Fixture.space, credential: Fixture.credential)
    let app = try XCTUnwrap(captured.choices.first)
    XCTAssertEqual(captured.choices.count, 1)
    XCTAssertEqual(app.name, "Office & Docs")
    XCTAssertEqual(app.mediaType, "text/plain")
    XCTAssertTrue(app.isDefault)
    let browser = try await client.prepareBrowserOpen(
      app, from: captured, credential: Fixture.credential)
    XCTAssertEqual(
      browser.absoluteString,
      "https://cloud.example.test/install/web/?file_id=storage%21node%26A#/open")

    let requests = await transport.recorded()
    XCTAssertEqual(
      requests.map(\.httpMethod),
      ["GET", "GET", "GET", "GET", "GET", "PROPFIND", "PROPFIND", "PROPFIND", "POST"])
    for index in [1, 3] {
      let list = requests[index]
      XCTAssertEqual(list.url?.path, "/install/app/list")
      XCTAssertNil(list.value(forHTTPHeaderField: "Authorization"))
      XCTAssertFalse(list.httpShouldHandleCookies)
    }
    let grant = try XCTUnwrap(requests.last)
    XCTAssertEqual(grant.url?.path, "/install/app/open-with-web")
    XCTAssertNil(grant.url?.query)
    XCTAssertEqual(
      grant.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-versions-token")
    XCTAssertEqual(
      String(data: try XCTUnwrap(grant.httpBody), encoding: .utf8),
      "file_id=storage%21node%26A&app_name=Office%20%26%20Docs")
    XCTAssertEqual(
      grant.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
    XCTAssertTrue(requests.allSatisfy { $0.url?.host == "cloud.example.test" })
  }

  func testMalformedAndForeignAdvertisementsStopBeforeRegistryOrGrant() async throws {
    let cases: [(HTTPResponse, CloudError?)] = [
      (Self.capability(enabled: "true"), .invalidResponse),
      (Self.capability(enabled: false), nil),
      (Self.capability(list: "/app/list"), .invalidEndpoint),
      (Self.capability(list: "https://foreign.example.test/app/list"), .invalidEndpoint),
      (Self.capability(open: "app/%2e%2e/app/open-with-web"), .invalidEndpoint),
      (Self.capability(open: "app/open-with-web?unverified=1"), .invalidEndpoint),
      (
        Self.capability(open: "https://user@cloud.example.test/install/app/open-with-web"),
        .invalidEndpoint
      ),
    ]
    for (capability, expected) in cases {
      let transport = SearchFixtureTransport([capability])
      let client = ServerDocumentAppsClient(account: Fixture.account, transport: transport)
      do {
        _ = try await client.list(
          for: Fixture.item(), in: Fixture.space, credential: Fixture.credential)
        XCTFail("Unverified provider reached its registry")
      } catch {
        if let expected {
          XCTAssertEqual(error as? CloudError, expected)
        } else {
          XCTAssertEqual(error as? ServerDocumentAppError, .unsupported)
        }
      }
      let recorded = await transport.recorded()
      XCTAssertEqual(recorded.count, 1)
    }
  }

  func testTaggedRootInstallationUsesAbsoluteAdvertisedRegistryRoute() async throws {
    let transport = SearchFixtureTransport([
      Self.capability(list: "/app/list", open: "/app/open-with-web"), Self.registry(),
    ])
    let item = Fixture.item(url: SearchFixtures.space.davRoot.appendingPathComponent("Plan.txt"))
    let client = ServerDocumentAppsClient(account: SearchFixtures.account, transport: transport)
    let catalog = try await client.list(
      for: item, in: SearchFixtures.space, credential: SearchFixtures.credential)
    XCTAssertEqual(catalog.choices.map(\.name), ["Office & Docs"])
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map { $0.url?.path }, ["/ocs/v1.php/cloud/capabilities", "/app/list"])
    XCTAssertNil(requests.last?.value(forHTTPHeaderField: "Authorization"))
  }

  func testStaleSelectionStopsAfterFreshRegistry() async throws {
    let transport = SearchFixtureTransport(
      [Self.capability(), Self.registry(), Self.capability(), Self.registry(provider: "Other")])
    let client = ServerDocumentAppsClient(account: Fixture.account, transport: transport)
    let captured = try await client.list(
      for: Fixture.item(), in: Fixture.space, credential: Fixture.credential)
    do {
      _ = try await client.prepareBrowserOpen(
        XCTUnwrap(captured.choices.first), from: captured, credential: Fixture.credential)
      XCTFail("Revoked app remained selectable")
    } catch { XCTAssertEqual(error as? ServerDocumentAppError, .staleSelection) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "GET", "GET"])
  }

  func testDeclaredVaultAndUnverifiedAncestorCannotReachLaunch() async throws {
    let noTraffic = SearchFixtureTransport([])
    let client = ServerDocumentAppsClient(account: Fixture.account, transport: noTraffic)
    do {
      _ = try await client.list(
        for: Fixture.item(encrypted: true), in: Fixture.space, credential: Fixture.credential)
      XCTFail("Vault item reached provider discovery")
    } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
    let initial = await noTraffic.recorded()
    XCTAssertTrue(initial.isEmpty)

    let transport = SearchFixtureTransport(
      [Self.capability(), Self.registry(), Self.capability(), Self.registry()]
        + Self.itemAdmission(exactRootMarkers: false))
    let fresh = ServerDocumentAppsClient(account: Fixture.account, transport: transport)
    let captured = try await fresh.list(
      for: Fixture.item(), in: Fixture.space, credential: Fixture.credential)
    do {
      _ = try await fresh.prepareBrowserOpen(
        XCTUnwrap(captured.choices.first), from: captured, credential: Fixture.credential)
      XCTFail("Unverified ordinary-path markers reached the grant request")
    } catch { XCTAssertEqual(error as? OrdinaryPlacementError, .unverifiedMetadata) }
    let requests = await transport.recorded()
    XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
  }

  func testExternalRedirectAndEscapedInstallationHandoffsAreUncertainWithoutRetry() async throws {
    for last in [
      SearchFixtures.json(#"{"uri":"https://external.example.test/private"}"#),
      SearchFixtures.json(#"{"uri":"/other/web/?file_id=secret"}"#),
      SearchFixtures.json(#"{"uri":"../other/web/"}"#),
      HTTPResponse(status: 302, body: Data("private-response".utf8)),
    ] {
      let transport = SearchFixtureTransport(
        [Self.capability(), Self.registry(), Self.capability(), Self.registry()]
          + Self.itemAdmission() + [last])
      let client = ServerDocumentAppsClient(account: Fixture.account, transport: transport)
      let captured = try await client.list(
        for: Fixture.item(), in: Fixture.space, credential: Fixture.credential)
      do {
        _ = try await client.prepareBrowserOpen(
          XCTUnwrap(captured.choices.first), from: captured, credential: Fixture.credential)
        XCTFail("Unsafe browser address escaped the grant")
      } catch { XCTAssertEqual(error as? ServerDocumentAppError, .outcomeUncertain) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 9)
      XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 1)
    }
  }

  func testCancellationBeforeGrantStopsAndCancellationAfterDispatchStaysUncertain() async throws {
    let item = Fixture.item()
    let space = Fixture.space
    let credential = Fixture.credential
    let response = SearchFixtures.json(#"{"uri":"/install/web/#/open"}"#)
    let responses =
      [Self.capability(), Self.registry(), Self.capability(), Self.registry()]
      + Self.itemAdmission() + [response]
    for boundary in [5, 9] {
      let transport = SearchFixtureTransport(responses, cancelAtRequest: boundary)
      let client = ServerDocumentAppsClient(account: Fixture.account, transport: transport)
      let task = Task { @Sendable in
        let captured = try await client.list(for: item, in: space, credential: credential)
        guard let choice = captured.choices.first else { throw CloudError.invalidResponse }
        return try await client.prepareBrowserOpen(choice, from: captured, credential: credential)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled browser grant returned an address")
      } catch {
        if boundary == 5 {
          XCTAssertTrue(error is CancellationError)
        } else {
          XCTAssertEqual(error as? ServerDocumentAppError, .outcomeUncertain)
        }
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, boundary)
      XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, boundary == 5 ? 0 : 1)
    }
  }

  private static func capability(
    list: String = "app/list", open: String = "app/open-with-web", enabled: Any = true
  ) -> HTTPResponse {
    let provider = ["enabled": enabled, "apps_url": list, "open_web_url": open]
    let object = [
      "ocs": [
        "meta": ["statuscode": 100],
        "data": ["capabilities": ["files": ["app_providers": [provider]]]],
      ] as [String: Any]
    ]
    return HTTPResponse(status: 200, body: try! JSONSerialization.data(withJSONObject: object))
  }

  private static func registry(provider: String = "Office & Docs") -> HTTPResponse {
    SearchFixtures.json(
      """
      {"mime-types":[{"mime_type":"text/plain","ext":"txt","default_application":"\(provider)",
        "app_providers":[{"name":"\(provider)","icon":"https://external.example.test/icon"}]},
        {"mime_type":"application/pdf","ext":"pdf","app_providers":[{"name":"PDF"}]}]}
      """)
  }

  private static func itemAdmission(exactRootMarkers: Bool = true) -> [HTTPResponse] {
    let root = CloudItem(
      id: Fixture.space.rootItemID, name: "storage-id", url: Fixture.space.davRoot, isFolder: true,
      size: nil, modifiedAt: nil, etag: nil)
    let rootRow = Fixture.sourceRow(root)
    let fileRow = Fixture.sourceRow(Fixture.item())
    let strictRoot =
      exactRootMarkers
      ? rootRow
      : rootRow.replacingOccurrences(of: "<v:integrity-id></v:integrity-id>", with: "")
    return Fixture.metadata()
      + [SearchFixtures.report([strictRoot]), SearchFixtures.report([fileRow])]
  }
}
