#if DEBUG
  import Foundation
  import XCTest

  @testable import RaiunCore

  @MainActor
  final class GuestInvitationCreateTransportTests: XCTestCase {
    func testExplicitPOSTKeepsOpaqueSegmentsAndCannotWidenGetOrGenericPolicies() async throws {
      let server = serverURL()
      let request = try request(server)
      XCTAssertEqual(
        request.url?.absoluteString,
        server.absoluteString
          + "/graph/v1beta1/drives/drive%2Fa%3Fb%23c/items/item%2F%252e%2F%C3%BC/invite")
      XCTAssertThrowsError(try GuestPermissionsEndpoint.admit(request, server: server))
      XCTAssertThrowsError(try EndpointPolicy.validate(try XCTUnwrap(request.url)))
      var get = request
      get.url = try GuestPermissionsEndpoint(
        server: server, driveID: "drive/a?b#c", itemID: "item/%2e/ü"
      ).url
      get.httpMethod = "GET"
      get.httpBody = nil
      get.setValue(nil, forHTTPHeaderField: "Content-Type")
      XCTAssertNoThrow(try GuestPermissionsEndpoint.admit(get, server: server))
      XCTAssertThrowsError(try GuestInvitationCreatePolicy.admit(get, server: server))
      let body = GuestCreateFixtures.created().body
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
        recorded.first?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-only")
      for posted in recorded {
        XCTAssertEqual(try postedBody(posted), request.httpBody)
      }
    }

    private func postedBody(_ request: URLRequest) throws -> Data {
      if let body = request.httpBody { return body }
      // Foundation can hand URLProtocol the POST bytes as a stream.
      let stream = try XCTUnwrap(request.httpBodyStream)
      stream.open()
      defer { stream.close() }
      let bufferSize = 1_025
      var buffer = [UInt8](repeating: 0, count: bufferSize)
      var result = Data()
      while true {
        let count = stream.read(&buffer, maxLength: bufferSize)
        guard count >= 0, result.count + count <= 1_024 else {
          throw CloudError.invalidResponse
        }
        if count == 0 { return result }
        result.append(contentsOf: buffer.prefix(count))
      }
    }

    func testOtherRoutesMethodsRecipientsFieldsOrNoncanonicalJSONNeverReachFoundation() async throws
    {
      let server = serverURL()
      let valid = try request(server)
      install(valid.url!, .body(200, [:], Data(), finish: true))
      var invalid: [URLRequest] = []
      for address in [
        valid.url!.absoluteString.replacingOccurrences(
          of: "guest-create.example.test", with: "foreign.example.test"),
        valid.url!.absoluteString.replacingOccurrences(of: "/invite", with: "/permissions"),
        valid.url!.absoluteString.replacingOccurrences(of: "v1beta1", with: "v1.0"),
        valid.url!.absoluteString + "/permission", valid.url!.absoluteString + "?token=private",
        valid.url!.absoluteString + "#fragment",
      ] {
        var changed = valid
        changed.url = URL(string: address)
        invalid.append(changed)
      }
      for method in ["GET", "PUT", "PATCH", "DELETE", "PROPFIND"] {
        var changed = valid
        changed.httpMethod = method
        invalid.append(changed)
      }
      let source = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: valid.httpBody!) as? [String: Any])
      var bodies: [Data] = [
        Data("{}".utf8), valid.httpBody! + Data(" ".utf8),
        Data(repeating: 32, count: GuestInvitationCreatePolicy.maximumRequestBytes + 1),
      ]
      let changes: [[String: Any]] = [
        ["sendInvitation": false], ["@libre.graph.permissions.actions": ["all"]],
        ["roles": [GuestCreateFixtures.viewer, GuestCreateFixtures.editor]],
        ["recipients": [["email": "first@example.test"], ["email": "second@example.test"]]],
        ["recipients": [["email": "guest@example.test", "objectId": "member"]]],
        ["expirationDateTime": NSNull()],
      ]
      for change in changes {
        var object = source
        object.merge(change) { _, new in new }
        bodies.append(try JSONSerialization.data(withJSONObject: object, options: .sortedKeys))
      }
      bodies.append(
        Data(
          "{\"recipients\":[{\"email\":\"guest@example.test\"}],\"roles\":[\"\(GuestCreateFixtures.editor)\"],\"roles\":[\"\(GuestCreateFixtures.viewer)\"]}"
            .utf8))
      for body in bodies {
        var changed = valid
        changed.httpBody = body
        invalid.append(changed)
      }
      for (header, value) in [
        ("Cookie", "private=value"), ("Host", "foreign.example.test"),
        ("Content-Type", "text/plain"),
      ] {
        var changed = valid
        changed.setValue(value, forHTTPHeaderField: header)
        invalid.append(changed)
      }
      for request in invalid {
        do {
          _ = try await transport(server).send(request, maximumResponseBytes: 32)
          XCTFail("Unadmitted create reached Foundation")
        } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      }
      let requests = FavoriteActionProtocol.state.withLock {
        $0.requests.filter { $0.url == valid.url }
      }
      XCTAssertTrue(requests.isEmpty)
    }

    func testRedirectsNeverReplayPostAndDeclaredStreamedOrPartialResponsesAreRefused() async throws
    {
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
      for headers in [[:], ["Content-Length": "9"], ["Content-Range": "bytes 0-8/9"]] {
        let server = serverURL()
        let source = try request(server)
        install(source.url!, .body(200, headers, Data(repeating: 65, count: 9), finish: true))
        do {
          _ = try await transport(server).send(source, maximumResponseBytes: 8)
          XCTFail("Unbounded or partial response accepted")
        } catch {
          XCTAssertEqual(
            error as? CloudError,
            headers["Content-Range"] == nil ? .responseTooLarge : .invalidResponse)
        }
      }
    }

    func testNativeCancellationAndPrivateErrorsAreBoundedAndNotAutomaticallyRetried() async throws {
      let server = serverURL()
      let source = try request(server)
      let started = expectation(description: "Started")
      let stopped = expectation(description: "Stopped")
      install(
        source.url!, .body(200, [:], Data(), finish: false), started: { started.fulfill() },
        stopped: { stopped.fulfill() })
      let native = transport(server)
      let task = Task { try await native.send(source, maximumResponseBytes: 32) }
      let began = await XCTWaiter().fulfillment(of: [started], timeout: 3)
      XCTAssertEqual(began, .completed)
      task.cancel()
      do {
        _ = try await task.value
        XCTFail("Cancelled native stream succeeded")
      } catch { XCTAssertTrue(error is CancellationError) }
      let ended = await XCTWaiter().fulfillment(of: [stopped], timeout: 3)
      XCTAssertEqual(ended, .completed)
      install(
        source.url!,
        .failure(
          URLError(
            .cannotConnectToHost,
            userInfo: [NSURLErrorFailingURLStringErrorKey: "https://private.invalid/token"])))
      do {
        _ = try await native.send(source, maximumResponseBytes: 32)
        XCTFail("Failed native request succeeded")
      } catch {
        XCTAssertEqual(error as? CloudError, .network)
        XCTAssertFalse(String(describing: error).contains("private.invalid"))
      }
      let requests = FavoriteActionProtocol.state.withLock {
        $0.requests.filter { $0.url == source.url }
      }
      XCTAssertEqual(requests.count, 2)
    }

    private func serverURL() -> URL {
      URL(string: "https://guest-create.example.test/install/\(UUID().uuidString)")!
    }
    private func transport(_ server: URL) -> GuestInvitationCreateTransport {
      GuestInvitationCreateTransport(server: server, testProtocolClass: FavoriteActionProtocol.self)
    }
    private func request(_ server: URL) throws -> URLRequest {
      try GuestInvitationCreatePolicy.request(
        server: server, driveID: "drive/a?b#c", itemID: "item/%2e/ü",
        draft: GuestCreateFixtures.draft, credential: .bearer("fixture-only"))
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
