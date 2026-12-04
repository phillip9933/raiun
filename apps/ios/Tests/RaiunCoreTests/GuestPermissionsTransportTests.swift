#if DEBUG
  import Foundation
  import XCTest

  @testable import RaiunCore

  @MainActor
  final class GuestPermissionsTransportTests: XCTestCase {
    func testNativeOpaqueGETRemainsScopedAndDoesNotRetainCookies() async throws {
      let server = serverURL()
      let request = try request(server)
      let body = GuestPermissionsFixtures.response().body
      install(
        request.url!,
        .body(200, ["Set-Cookie": "private=value; Secure; Path=/"], body, finish: true))
      for _ in 0..<2 {
        let result = try await transport(server).send(request, maximumResponseBytes: 1_024)
        XCTAssertEqual(result.body, body)
      }
      let recorded = FavoriteActionProtocol.state.withLock {
        $0.requests.filter { $0.url == request.url }
      }
      XCTAssertEqual(recorded.count, 2)
      XCTAssertNil(recorded.last?.value(forHTTPHeaderField: "Cookie"))
      XCTAssertEqual(
        recorded.first?.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
      XCTAssertTrue(
        request.url!.absoluteString.contains(
          "drive%2Fa%3Fb%23c/items/item%2F%252e%2F%C3%BC/permissions"))
    }

    func testWrongRouteMethodOriginBodyOrHeadersNeverReachFoundation() async throws {
      let server = serverURL()
      let valid = try request(server)
      install(valid.url!, .body(200, [:], Data(), finish: true))
      var invalid: [URLRequest] = []
      for address in [
        valid.url!.absoluteString.replacingOccurrences(
          of: "guest-transport.example.test", with: "foreign.example.test"),
        valid.url!.absoluteString.replacingOccurrences(of: "v1beta1", with: "v1.0"),
        valid.url!.absoluteString.replacingOccurrences(of: "/permissions", with: "/invite"),
        valid.url!.absoluteString.replacingOccurrences(of: "drive%2Fa%3Fb%23c", with: ".."),
        valid.url!.absoluteString.replacingOccurrences(of: "%2F", with: "%2f"),
        valid.url!.absoluteString + "/permission", valid.url!.absoluteString + "?token=private",
        valid.url!.absoluteString + "#fragment",
      ] {
        var changed = valid
        changed.url = URL(string: address)
        invalid.append(changed)
      }
      for method in ["POST", "PATCH", "DELETE", "PROPFIND"] {
        var changed = valid
        changed.httpMethod = method
        invalid.append(changed)
      }
      var changed = valid
      changed.httpBody = Data("private".utf8)
      invalid.append(changed)
      changed = valid
      changed.setValue("private=value", forHTTPHeaderField: "Cookie")
      invalid.append(changed)
      changed = valid
      changed.setValue("foreign.example.test", forHTTPHeaderField: "Host")
      invalid.append(changed)
      changed = valid
      changed.httpShouldHandleCookies = true
      invalid.append(changed)
      for candidate in invalid {
        do {
          _ = try await transport(server).send(candidate, maximumResponseBytes: 32)
          XCTFail("Unadmitted request reached Foundation")
        } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      }
      let recorded = FavoriteActionProtocol.state.withLock {
        $0.requests.filter { $0.url == valid.url }
      }
      XCTAssertTrue(recorded.isEmpty)
      for id in [
        "", " ", ".", "..", "a//b", "a/../b", "a\\b", "bad\nvalue",
        String(repeating: "a", count: 4_097),
      ] {
        XCTAssertThrowsError(
          try GuestPermissionsEndpoint(server: server, driveID: id, itemID: "item"))
        XCTAssertThrowsError(
          try GuestPermissionsEndpoint(server: server, driveID: "drive", itemID: id))
      }
    }

    func testSameAndCrossOriginRedirectsAreRefusedWithNativePositiveControl() async throws {
      for foreign in [false, true] {
        let server = serverURL()
        let source = try request(server)
        let destination =
          foreign
          ? URL(string: "https://foreign.example.test/\(UUID().uuidString)")!
          : server.appendingPathComponent("redirected")
        install(source.url!, .redirect(destination))
        install(destination, .body(200, [:], Data("followed".utf8), finish: true))
        let response = try await transport(server).send(source, maximumResponseBytes: 32)
        XCTAssertEqual(response.status, 302)
        let followed = FavoriteActionProtocol.state.withLock {
          $0.requests.filter { $0.url == destination }
        }
        XCTAssertTrue(followed.isEmpty)
      }
      let source = serverURL()
      let destination = serverURL()
      install(source, .redirect(destination))
      install(destination, .body(200, [:], Data("followed".utf8), finish: true))
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [FavoriteActionProtocol.self]
      let session = URLSession(configuration: configuration)
      defer { session.invalidateAndCancel() }
      let (data, response) = try await session.data(for: URLRequest(url: source))
      XCTAssertEqual(response.url, destination)
      XCTAssertEqual(data, Data("followed".utf8))
    }

    func testNativeDeclaredStreamedAndPartialResponseBounds() async throws {
      for headers in [[:], ["Content-Length": "9"], ["Content-Range": "bytes 0-8/9"]] {
        let server = serverURL()
        let request = try request(server)
        install(request.url!, .body(200, headers, Data(repeating: 65, count: 9), finish: true))
        do {
          _ = try await transport(server).send(request, maximumResponseBytes: 8)
          XCTFail("Unbounded or partial response accepted")
        } catch {
          XCTAssertEqual(
            error as? CloudError,
            headers["Content-Range"] == nil ? .responseTooLarge : .invalidResponse)
        }
      }
    }

    func testNativeCancellationAndErrorsCannotReturnMetadataOrLeakPrivateURLs() async throws {
      let server = serverURL()
      let request = try request(server)
      let started = expectation(description: "Started")
      let stopped = expectation(description: "Stopped")
      install(
        request.url!, .body(200, [:], Data(), finish: false), started: { started.fulfill() },
        stopped: { stopped.fulfill() })
      let transport = transport(server)
      let task = Task { try await transport.send(request, maximumResponseBytes: 32) }
      let began = await XCTWaiter().fulfillment(of: [started], timeout: 3)
      XCTAssertEqual(began, .completed)
      task.cancel()
      do {
        _ = try await task.value
        XCTFail("Cancelled stream succeeded")
      } catch { XCTAssertTrue(error is CancellationError) }
      let ended = await XCTWaiter().fulfillment(of: [stopped], timeout: 3)
      XCTAssertEqual(ended, .completed)
      install(
        request.url!,
        .failure(
          URLError(
            .cannotConnectToHost,
            userInfo: [NSURLErrorFailingURLStringErrorKey: "https://private.invalid/token"])))
      do {
        _ = try await transport.send(request, maximumResponseBytes: 32)
        XCTFail("Failed transport succeeded")
      } catch {
        XCTAssertEqual(error as? CloudError, .network)
        XCTAssertFalse(String(describing: error).contains("private.invalid"))
      }
    }

    private func serverURL() -> URL {
      URL(string: "https://guest-transport.example.test/install/\(UUID().uuidString)")!
    }
    private func transport(_ server: URL) -> GuestPermissionsTransport {
      GuestPermissionsTransport(server: server, testProtocolClass: FavoriteActionProtocol.self)
    }
    private func request(_ server: URL) throws -> URLRequest {
      var request = URLRequest(
        url: try GuestPermissionsEndpoint(
          server: server, driveID: "drive/a?b#c", itemID: "item/%2e/ü"
        ).url)
      request.httpMethod = "GET"
      request.httpShouldHandleCookies = false
      request.setValue("Bearer synthetic-token", forHTTPHeaderField: "Authorization")
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
      request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
      request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
      return request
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
