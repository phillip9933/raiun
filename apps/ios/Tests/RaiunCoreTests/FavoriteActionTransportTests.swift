#if DEBUG
  import Foundation
  import XCTest
  @testable import RaiunCore

  @MainActor
  final class FavoriteActionTransportTests: XCTestCase {
    func testOpaquePercentAndUnicodeRoundTripWithoutBecomingPathSyntax() throws {
      let server = serverURL()
      let request = try FavoriteActionPolicy.request(
        server: server, resourceID: "id%2F?#caf\u{00e9}", favorite: true,
        credential: .basic(username: "synthetic", password: "password"),
        initiatorID: UUID().uuidString)
      XCTAssertEqual(
        request.url?.absoluteString,
        server.absoluteString + "/graph/v1.0/me/drive/items/id%252F%3F%23caf%C3%A9/follow")
      XCTAssertNoThrow(try FavoriteActionPolicy.admit(request, server: server))
      for identifier in [
        "", " ", ".", "..", "back\\slash", "line\nfeed", String(repeating: "a", count: 4_097),
      ] {
        XCTAssertThrowsError(
          try FavoriteActionPolicy.request(
            server: server, resourceID: identifier, favorite: true,
            credential: .bearer("synthetic-token"), initiatorID: UUID().uuidString))
      }
    }

    func testNativeOpaqueSegmentRoundTripAndNoCookiesBetweenSessions() async throws {
      let server = serverURL()
      let first = try request(server)
      let second = try request(server, favorite: false)
      let firstURL = try XCTUnwrap(first.url)
      let secondURL = try XCTUnwrap(second.url)
      install(
        firstURL,
        .body(204, ["Set-Cookie": "synthetic=value; Secure; Path=/"], Data(), finish: true))
      install(secondURL, .body(200, [:], Data("ok".utf8), finish: true))
      let transport = transport(server)
      let response = try await transport.send(first, maximumResponseBytes: 32)
      XCTAssertEqual(response.status, 204)
      let next = try await transport.send(second, maximumResponseBytes: 32)
      XCTAssertEqual(next.body, Data("ok".utf8))
      let requests = FavoriteActionProtocol.state.withLock {
        $0.requests.filter { $0.url == firstURL || $0.url == secondURL }
      }
      XCTAssertEqual(requests.count, 2)
      XCTAssertEqual(
        requests.first?.url?.absoluteString,
        server.absoluteString + "/graph/v1.0/me/drive/items/storage$id!%2Ffolder%20name/follow")
      XCTAssertNil(requests.last?.value(forHTTPHeaderField: "Cookie"))
      XCTAssertEqual(
        requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
      // Generic DAV admission remains strict even though this dedicated action permits one encoded slash.
      XCTAssertThrowsError(try EndpointPolicy.validate(firstURL))
    }

    func testForeignMalformedAndNonActionRequestsAreRejectedBeforeFoundation() async throws {
      let server = serverURL()
      let valid = try request(server)
      let url = try XCTUnwrap(valid.url)
      install(url, .body(204, [:], Data(), finish: true))
      var invalid: [URLRequest] = []
      for address in [
        url.absoluteString.replacingOccurrences(
          of: "favorite.example.test", with: "foreign.example.test"),
        url.absoluteString.replacingOccurrences(of: "%2F", with: "/"),
        url.absoluteString.replacingOccurrences(of: "%2F", with: "%2f"),
        url.absoluteString + "?query=private", url.absoluteString + "#fragment",
        server.absoluteString + "/graph/v1.0/me/drive/items/../follow",
        url.absoluteString.replacingOccurrences(of: "/follow", with: "/unfollow"),
      ] {
        var changed = valid
        changed.url = URL(string: address)
        invalid.append(changed)
      }
      var changed = valid
      changed.httpMethod = "GET"
      invalid.append(changed)
      changed = valid
      changed.httpBody = Data("unexpected".utf8)
      invalid.append(changed)
      changed = valid
      changed.setValue("synthetic=value", forHTTPHeaderField: "Cookie")
      invalid.append(changed)
      changed = valid
      changed.setValue("\"v1\"", forHTTPHeaderField: "If-Match")
      invalid.append(changed)
      for candidate in invalid {
        do {
          _ = try await transport(server).send(candidate, maximumResponseBytes: 32)
          XCTFail("Unadmitted action reached Foundation")
        } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      }
      let requests = FavoriteActionProtocol.state.withLock { $0.requests.filter { $0.url == url } }
      XCTAssertTrue(requests.isEmpty)
    }

    func testSameAndCrossOriginRedirectsAreRefused() async throws {
      for foreign in [false, true] {
        let server = serverURL()
        let source = try request(server)
        let destination =
          foreign
          ? URL(string: "https://other.example.test/\(UUID().uuidString)")!
          : server.appendingPathComponent("destination")
        install(try XCTUnwrap(source.url), .redirect(destination))
        install(destination, .body(200, [:], Data("unexpected".utf8), finish: true))
        let response = try await transport(server).send(source, maximumResponseBytes: 32)
        XCTAssertEqual(response.status, 302)
        let followed = FavoriteActionProtocol.state.withLock {
          $0.requests.filter { $0.url == destination }
        }
        XCTAssertTrue(followed.isEmpty)
      }
    }

    func testRedirectFixtureFollowsUnderDefaultFoundationPolicy() async throws {
      let source = serverURL()
      let destination = serverURL()
      install(source, .redirect(destination))
      install(destination, .body(200, [:], Data("followed".utf8), finish: true))
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [FavoriteActionProtocol.self]
      configuration.urlCredentialStorage = nil
      configuration.urlCache = nil
      configuration.timeoutIntervalForRequest = 3
      configuration.timeoutIntervalForResource = 5
      let session = URLSession(configuration: configuration)
      defer { session.invalidateAndCancel() }
      let (data, response) = try await session.data(for: URLRequest(url: source))
      XCTAssertEqual(response.url, destination)
      XCTAssertEqual(data, Data("followed".utf8))
    }

    func testDeclaredAndStreamedResponseLimitsAreEnforced() async throws {
      for headers in [[:], ["Content-Length": "9"]] {
        let server = serverURL()
        let request = try request(server)
        install(
          try XCTUnwrap(request.url),
          .body(200, headers, Data(repeating: 65, count: 9), finish: true))
        do {
          _ = try await transport(server).send(request, maximumResponseBytes: 8)
          XCTFail("Oversized response accepted")
        } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
      }
    }

    func testCancellationStopsNativeRequestAndCannotSucceed() async throws {
      let server = serverURL()
      let request = try request(server)
      let started = expectation(description: "Started")
      let stopped = expectation(description: "Stopped")
      install(
        try XCTUnwrap(request.url), .body(200, [:], Data(), finish: false),
        started: { started.fulfill() }, stopped: { stopped.fulfill() })
      let transport = transport(server)
      let task = Task { try await transport.send(request, maximumResponseBytes: 32) }
      let began = await XCTWaiter().fulfillment(of: [started], timeout: 3)
      XCTAssertEqual(began, .completed)
      task.cancel()
      do {
        _ = try await task.value
        XCTFail("Cancelled request succeeded")
      } catch { XCTAssertTrue(error is CancellationError) }
      let ended = await XCTWaiter().fulfillment(of: [stopped], timeout: 3)
      XCTAssertEqual(ended, .completed)
    }

    func testNativeErrorDoesNotExposePrivateURL() async throws {
      let server = serverURL()
      let request = try request(server)
      install(
        try XCTUnwrap(request.url),
        .failure(
          URLError(
            .cannotConnectToHost,
            userInfo: [NSURLErrorFailingURLStringErrorKey: "https://private.example.test/secret"])))
      do {
        _ = try await transport(server).send(request, maximumResponseBytes: 32)
        XCTFail("Failed request succeeded")
      } catch { XCTAssertEqual(error as? CloudError, .network) }
    }

    private func serverURL() -> URL {
      URL(string: "https://favorite.example.test/tenant/\(UUID().uuidString)")!
    }
    private func transport(_ server: URL) -> FavoriteActionTransport {
      FavoriteActionTransport(server: server, testProtocolClass: FavoriteActionProtocol.self)
    }
    private func request(_ server: URL, favorite: Bool = true) throws -> URLRequest {
      try FavoriteActionPolicy.request(
        server: server, resourceID: "storage$id!/folder name", favorite: favorite,
        credential: .bearer("synthetic-token"), initiatorID: UUID().uuidString)
    }
    private func install(
      _ url: URL, _ reply: FavoriteProtocolFixture.Reply,
      started: @escaping @Sendable () -> Void = {}, stopped: @escaping @Sendable () -> Void = {}
    ) {
      FavoriteActionProtocol.state.withLock {
        $0.fixtures[url] = FavoriteProtocolFixture(reply: reply, started: started, stopped: stopped)
      }
      addTeardownBlock {
        FavoriteActionProtocol.state.withLock { state in
          state.fixtures.removeValue(forKey: url)
          state.requests.removeAll { $0.url == url }
        }
      }
    }
  }
#endif
