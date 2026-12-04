#if DEBUG
  import Foundation
  import XCTest

  @testable import RaiunCore

  @MainActor
  final class ServerNotificationDismissalTransportTests: XCTestCase {
    func testFixedRouteUsesCanonicalSelectedBodyAndNoCookiePersistence() async throws {
      let server = serverURL()
      let ids = ["42", "é", "e\u{0301}", "opaque/a?b#%\\quoted\""]
      let request = try request(server, ids: ids)
      install(
        request.url!,
        .body(200, ["Set-Cookie": "private=value; Secure; Path=/"], Data(), finish: true))
      for _ in 0..<2 {
        let response = try await transport(server).send(request, maximumResponseBytes: 32)
        XCTAssertEqual(response.status, 200)
        XCTAssertTrue(response.body.isEmpty)
      }
      let received = FavoriteActionProtocol.state.withLock {
        $0.requests.filter { $0.url == request.url }
      }
      XCTAssertEqual(received.count, 2)
      XCTAssertEqual(received.first?.httpMethod, "DELETE")
      for sent in received {
        XCTAssertEqual(try FavoriteActionProtocol.submittedBody(sent), request.httpBody)
      }
      XCTAssertNil(received.last?.value(forHTTPHeaderField: "Cookie"))
      XCTAssertEqual(
        received.first?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-only")
      XCTAssertEqual(received.first?.value(forHTTPHeaderField: "OCS-APIRequest"), "true")
    }

    func testEmptyOrAlternateBodiesRoutesHeadersAndVerbsNeverEnterFoundation() async throws {
      let server = serverURL()
      let original = try request(server)
      install(original.url!, .body(200, [:], Data(), finish: true))
      var invalid: [URLRequest] = []
      for address in [
        original.url!.absoluteString + "/global", original.url!.absoluteString + "/42",
        original.url!.absoluteString + "?ids=42", original.url!.absoluteString + "#fragment",
        original.url!.absoluteString.replacingOccurrences(
          of: "notification-delete.example.test", with: "foreign.example.test"),
        original.url!.absoluteString.replacingOccurrences(of: "/install/", with: "/other/"),
      ] {
        var changed = original
        changed.url = URL(string: address)
        invalid.append(changed)
      }
      for method in ["GET", "POST", "PUT", "PATCH", "PROPFIND"] {
        var changed = original
        changed.httpMethod = method
        invalid.append(changed)
      }
      for (header, value) in [
        ("Cookie", "private=value"), ("Host", "foreign.example.test"), ("OCS-APIRequest", "false"),
        ("Content-Type", "text/plain"), ("Authorization", "Bearer "),
      ] {
        var changed = original
        changed.setValue(value, forHTTPHeaderField: header)
        invalid.append(changed)
      }
      for body in [
        "", "{}", "null", "{\"ids\":null}", "{\"ids\":[]}", "{\"ids\":[42]}",
        "{\"ids\":[\"42\",\"42\"]}", "{\"ids\":[\"deprovision\"]}",
        "{\"ids\":[\"42\"],\"all\":true}", "{\"ids\":[\"43\"],\"ids\":[\"42\"]}",
        "{\"ids\":[\"42\"]} ", "{\"ids\":[[[\"42\"]]]}",
      ] {
        var changed = original
        changed.httpBody = Data(body.utf8)
        invalid.append(changed)
      }
      var missing = original
      missing.httpBody = nil
      invalid.append(missing)
      var oversized = original
      oversized.httpBody = Data(
        repeating: 32, count: ServerNotificationDismissalPolicy.maximumRequestBytes + 1)
      invalid.append(oversized)
      for request in invalid {
        do {
          _ = try await transport(server).send(request, maximumResponseBytes: 32)
          XCTFail("Unadmitted dismissal entered Foundation")
        } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      }
      for bound in [0, ServerNotificationDismissalPolicy.maximumResponseBytes + 1] {
        do {
          _ = try await transport(server).send(original, maximumResponseBytes: bound)
          XCTFail("Unbounded dismissal entered Foundation")
        } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
      }
      let received = FavoriteActionProtocol.state.withLock {
        $0.requests.filter { $0.url == original.url }
      }
      XCTAssertTrue(received.isEmpty)
    }

    func testRedirectsCannotReplayDeleteAndResponseBytesStayBounded() async throws {
      for foreign in [true, false] {
        let server = serverURL()
        let original = try request(server)
        let destination =
          foreign
          ? URL(string: "https://foreign.example.test/\(UUID().uuidString)")!
          : server.appendingPathComponent("redirected")
        install(original.url!, .redirect(destination))
        install(destination, .body(200, [:], Data(), finish: true))
        let response = try await transport(server).send(original, maximumResponseBytes: 32)
        XCTAssertEqual(response.status, 302)
        let received = FavoriteActionProtocol.state.withLock {
          $0.requests.filter { $0.url == destination }
        }
        XCTAssertTrue(received.isEmpty)
      }
      for headers in [[:], ["Content-Length": "9"]] {
        let server = serverURL()
        let original = try request(server)
        install(original.url!, .body(200, headers, Data(repeating: 65, count: 9), finish: true))
        do {
          _ = try await transport(server).send(original, maximumResponseBytes: 8)
          XCTFail("Unbounded response accepted")
        } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
      }
    }

    func testNativeCancellationAndErrorsDoNotRetryOrExposePrivateTransportDetails() async throws {
      let server = serverURL()
      let original = try request(server)
      let started = expectation(description: "Started")
      let stopped = expectation(description: "Stopped")
      install(
        original.url!, .body(200, [:], Data(), finish: false), started: { started.fulfill() },
        stopped: { stopped.fulfill() })
      let native = transport(server)
      let task = Task { try await native.send(original, maximumResponseBytes: 32) }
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
        original.url!,
        .failure(
          URLError(
            .cannotConnectToHost,
            userInfo: [NSURLErrorFailingURLStringErrorKey: "https://private.invalid/token"])))
      do {
        _ = try await native.send(original, maximumResponseBytes: 32)
        XCTFail("Failed request succeeded")
      } catch {
        XCTAssertEqual(error as? CloudError, .network)
        XCTAssertFalse(String(describing: error).contains("private.invalid"))
      }
      let received = FavoriteActionProtocol.state.withLock {
        $0.requests.filter { $0.url == original.url }
      }
      XCTAssertEqual(received.count, 2)
    }

    private func serverURL() -> URL {
      URL(string: "https://notification-delete.example.test/install/\(UUID().uuidString)")!
    }
    private func request(_ server: URL, ids: [String] = ["42"]) throws -> URLRequest {
      try ServerNotificationDismissalPolicy.request(
        server: server, ids: ids, credential: .bearer("fixture-only"))
    }
    private func transport(_ server: URL) -> ServerNotificationDismissalTransport {
      ServerNotificationDismissalTransport(
        server: server, testProtocolClass: FavoriteActionProtocol.self)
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
