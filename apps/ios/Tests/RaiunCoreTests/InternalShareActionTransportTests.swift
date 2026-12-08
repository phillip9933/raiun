#if DEBUG
  import Foundation
  import XCTest

  @testable import RaiunCore

  @MainActor
  final class InternalShareActionTransportTests: XCTestCase {
    func testNativeCreateAndRevokeRemainScopedAndDoNotShareCookies() async throws {
      let server = serverURL()
      let create = try request(server)
      let revoke = try request(server, deleting: true)
      install(
        create.url!,
        .body(
          200, ["Set-Cookie": "private=value; Secure; Path=/"], Data("created".utf8), finish: true))
      install(revoke.url!, .body(200, [:], Data("revoked".utf8), finish: true))
      let first = try await transport(server).send(create, maximumResponseBytes: 32)
      let second = try await transport(server).send(revoke, maximumResponseBytes: 32)
      XCTAssertEqual(first.body, Data("created".utf8))
      XCTAssertEqual(second.body, Data("revoked".utf8))
      let requests = FavoriteActionProtocol.state.withLock {
        $0.requests.filter { $0.url == create.url || $0.url == revoke.url }
      }
      XCTAssertEqual(requests.count, 2)
      XCTAssertEqual(
        requests.last?.url?.absoluteString,
        server.absoluteString
          + "/ocs/v2.php/apps/files_sharing/api/v1/shares/share%2Fid?format=json")
      XCTAssertNil(requests.last?.value(forHTTPHeaderField: "Cookie"))
      XCTAssertEqual(
        requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
    }

    func testMalformedOriginRouteMethodFormAndHeadersNeverReachFoundation() async throws {
      let server = serverURL()
      let valid = try request(server)
      install(valid.url!, .body(200, [:], Data(), finish: true))
      var invalid: [URLRequest] = []
      for address in [
        valid.url!.absoluteString.replacingOccurrences(
          of: "internal-share.example.test", with: "foreign.example.test"),
        valid.url!.absoluteString.replacingOccurrences(of: "format=json", with: "format=xml"),
        server.absoluteString + "/ocs/v2.php/apps/files_sharing/api/v1/other?format=json",
        valid.url!.absoluteString + "&space=other", valid.url!.absoluteString + "#fragment",
      ] {
        var changed = valid
        changed.url = URL(string: address)
        invalid.append(changed)
      }
      var changed = valid
      changed.httpMethod = "PUT"
      invalid.append(changed)
      changed = valid
      changed.setValue("private=value", forHTTPHeaderField: "Cookie")
      invalid.append(changed)
      for body in [
        "permissions=0&shareType=0&shareWith=person&space=target",
        "permissions=1&shareType=3&shareWith=person&space=target",
        "password=private&permissions=1&shareType=0&shareWith=person&space=target",
        "permissions=1&shareType=0&shareWith=person&space=target&permissions=1",
        "permissions=1&shareType=0&shareWith=person+name&space=target",
        "permissions=01&shareType=0&shareWith=person&space=target",
      ] {
        changed = valid
        changed.httpBody = Data(body.utf8)
        invalid.append(changed)
      }
      let revoke = try request(server, deleting: true)
      for segment in ["share/id", "share%2fid", ".", "%2E%2E"] {
        changed = revoke
        changed.url = URL(
          string: server.absoluteString + "/ocs/v2.php/apps/files_sharing/api/v1/shares/" + segment
            + "?format=json")
        invalid.append(changed)
      }
      for candidate in invalid {
        do {
          _ = try await transport(server).send(candidate, maximumResponseBytes: 32)
          XCTFail("An unadmitted action reached Foundation")
        } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      }
      let requests = FavoriteActionProtocol.state.withLock {
        $0.requests.filter { $0.url == valid.url }
      }
      XCTAssertTrue(requests.isEmpty)
    }

    func testNativePermissionUpdateAdmitsOnlySingleGrantRouteAndCanonicalPermissionsField()
      async throws
    {
      let server = serverURL()
      let update = try InternalShareActionPolicy.updateRequest(
        server: server, shareID: "grant/id+%2F", permissions: 19,
        credential: .bearer("synthetic-token"))
      install(update.url!, .body(200, [:], Data("updated".utf8), finish: true))
      var invalid: [URLRequest] = []
      for body in [
        "permissions=+1", "permissions=01", "permissions=+", "permissions=2", "permissions=33",
        "%70ermissions=1", "permissions=%31", "permissions=1&permissions=1", "permissions=1&name=a",
        "permissions=1&role=a", "permissions=1&expireDate=", "permissions=1&password=a",
      ] {
        var changed = update
        changed.httpBody = Data(body.utf8)
        invalid.append(changed)
      }
      for segment in ["", "/pending/grant", "/grant/id", "/grant%2fid", "/%2E%2E"] {
        var changed = update
        changed.url = URL(
          string: server.absoluteString + "/" + InternalShareActionPolicy.route
            + segment + "?format=json")
        invalid.append(changed)
      }
      var changed = update
      changed.setValue(nil, forHTTPHeaderField: "Content-Type")
      invalid.append(changed)
      for candidate in invalid {
        do {
          _ = try await transport(server).send(candidate, maximumResponseBytes: 32)
          XCTFail("An invalid update reached the native sender")
        } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      }
      let response = try await transport(server).send(update, maximumResponseBytes: 32)
      XCTAssertEqual(response.body, Data("updated".utf8))
      let requests = FavoriteActionProtocol.state.withLock {
        $0.requests.filter { $0.url == update.url }
      }
      XCTAssertEqual(requests.count, 1)
      XCTAssertEqual(requests.first?.httpMethod, "PUT")
      XCTAssertNil(requests.first?.value(forHTTPHeaderField: "Cookie"))
    }

    func testSameAndCrossOriginRedirectsAreRefusedWithPositiveFoundationControl() async throws {
      for foreign in [false, true] {
        let server = serverURL()
        let source = try request(server)
        let destination =
          foreign
          ? URL(string: "https://other.example.test/\(UUID().uuidString)")!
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

    func testDeclaredAndStreamedOverflowAndRedactedNativeFailure() async throws {
      for headers in [[:], ["Content-Length": "9"]] {
        let server = serverURL()
        let request = try request(server)
        install(request.url!, .body(200, headers, Data(repeating: 65, count: 9), finish: true))
        do {
          _ = try await transport(server).send(request, maximumResponseBytes: 8)
          XCTFail("An oversized response was accepted")
        } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
      }
      let server = serverURL()
      let request = try request(server)
      install(
        request.url!,
        .failure(
          URLError(
            .cannotConnectToHost,
            userInfo: [NSURLErrorFailingURLStringErrorKey: "https://private.example.test/token"])))
      do {
        _ = try await transport(server).send(request, maximumResponseBytes: 32)
        XCTFail("Native failure succeeded")
      } catch {
        XCTAssertEqual(error as? CloudError, .network)
        XCTAssertFalse(String(describing: error).contains("private"))
      }
    }

    func testCancellationActuallyStopsTheNativeRequest() async throws {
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
        XCTFail("Cancelled request succeeded")
      } catch { XCTAssertTrue(error is CancellationError) }
      let ended = await XCTWaiter().fulfillment(of: [stopped], timeout: 3)
      XCTAssertEqual(ended, .completed)
    }

    private func serverURL() -> URL {
      URL(string: "https://internal-share.example.test/tenant/\(UUID().uuidString)")!
    }

    private func request(_ server: URL, deleting: Bool = false) throws -> URLRequest {
      try InternalShareActionPolicy.request(
        server: server, shareID: deleting ? "share/id" : nil,
        fields: deleting
          ? nil
          : [
            "space": "target", "shareType": "0", "shareWith": "person", "permissions": "1",
          ],
        credential: .bearer("synthetic-token"))
    }

    private func transport(_ server: URL) -> InternalShareActionTransport {
      InternalShareActionTransport(server: server, testProtocolClass: FavoriteActionProtocol.self)
    }

    private func install(
      _ url: URL, _ reply: FavoriteProtocolFixture.Reply,
      started: @escaping @Sendable () -> Void = {}, stopped: @escaping @Sendable () -> Void = {}
    ) {
      FavoriteActionProtocol.state.withLock {
        $0.fixtures[url] = FavoriteProtocolFixture(reply: reply, started: started, stopped: stopped)
      }
      addTeardownBlock {
        FavoriteActionProtocol.state.withLock {
          $0.fixtures.removeValue(forKey: url)
          $0.requests.removeAll { $0.url == url }
        }
      }
    }
  }
#endif
