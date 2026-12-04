#if DEBUG
  import Foundation
  import XCTest

  @testable import RaiunCore

  @MainActor
  final class GuestPermissionMutationTransportTests: XCTestCase {
    func testExactPatchAndDeleteKeepOpaqueSegmentsAndDoNotWidenOtherTransports() async throws {
      for update in [true, false] {
        let server = serverURL()
        let request = try request(server, update: update)
        XCTAssertEqual(
          request.url?.absoluteString,
          server.absoluteString
            + "/graph/v1beta1/drives/drive%2Fa%3Fb%23c/items/item%2F%252e%2F%C3%BC/permissions/guest%2F%252e%2F%C3%BC%3F%23"
        )
        XCTAssertThrowsError(try GuestPermissionsEndpoint.admit(request, server: server))
        XCTAssertThrowsError(try GuestInvitationCreatePolicy.admit(request, server: server))
        XCTAssertThrowsError(try EndpointPolicy.validate(try XCTUnwrap(request.url)))
        let response =
          update ? GuestMutationFixtures.updated() : HTTPResponse(status: 204, body: Data())
        install(
          request.url!,
          .body(
            response.status, ["Set-Cookie": "private=value; Secure; Path=/"], response.body,
            finish: true))
        for _ in 0..<2 {
          let received = try await transport(server).send(request, maximumResponseBytes: 1_024)
          XCTAssertEqual(received.body, response.body)
          XCTAssertEqual(received.status, response.status)
        }
        let recorded = FavoriteActionProtocol.state.withLock {
          $0.requests.filter { $0.url == request.url }
        }
        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(recorded.first?.httpMethod, update ? "PATCH" : "DELETE")
        for sent in recorded {
          XCTAssertEqual(try FavoriteActionProtocol.submittedBody(sent), request.httpBody)
        }
        XCTAssertNil(recorded.last?.value(forHTTPHeaderField: "Cookie"))
        XCTAssertEqual(
          recorded.first?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-only")
      }
    }

    func testNoncanonicalRoutesMethodsHeadersAndPayloadsNeverReachFoundation() async throws {
      let server = serverURL()
      let patch = try request(server, update: true)
      let delete = try request(server, update: false)
      install(patch.url!, .body(200, [:], Data(), finish: true))
      var invalid: [URLRequest] = []
      for original in [patch, delete] {
        for address in [
          original.url!.absoluteString.replacingOccurrences(
            of: "guest-mutate.example.test", with: "foreign.example.test"),
          original.url!.absoluteString.replacingOccurrences(of: "v1beta1", with: "v1.0"),
          original.url!.absoluteString.replacingOccurrences(of: "/permissions/", with: "/invite/"),
          original.url!.absoluteString + "/child", original.url!.absoluteString + "?token=private",
          original.url!.absoluteString + "#fragment",
          original.url!.absoluteString.replacingOccurrences(of: "%C3%BC", with: "%c3%bc"),
        ] {
          var changed = original
          changed.url = URL(string: address)
          invalid.append(changed)
        }
        for method in ["GET", "POST", "PUT", "PROPFIND"] {
          var changed = original
          changed.httpMethod = method
          invalid.append(changed)
        }
        for (header, value) in [
          ("Cookie", "private=value"), ("Host", "foreign.example.test"),
          ("If-Match", "\"unverified\""),
        ] {
          var changed = original
          changed.setValue(value, forHTTPHeaderField: header)
          invalid.append(changed)
        }
      }
      let objects: [[String: Any]] = [
        ["roles": [GuestCreateFixtures.viewer]], ["expirationDateTime": NSNull()],
        [
          "roles": [GuestCreateFixtures.viewer, GuestCreateFixtures.editor],
          "expirationDateTime": NSNull(),
        ],
        [
          "roles": [GuestCreateFixtures.viewer], "expirationDateTime": NSNull(),
          "recipients": [["email": "guest@example.test"]],
        ],
        ["roles": [GuestCreateFixtures.viewer], "expirationDateTime": true],
        ["roles": ["unknown"], "expirationDateTime": NSNull()],
      ]
      var bodies = try objects.map {
        try JSONSerialization.data(withJSONObject: $0, options: .sortedKeys)
      }
      bodies += [
        patch.httpBody! + Data(" ".utf8),
        Data(repeating: 32, count: GuestPermissionMutationPolicy.maximumRequestBytes + 1),
        Data(
          "{\"expirationDateTime\":null,\"roles\":[\"\(GuestCreateFixtures.editor)\"],\"roles\":[\"\(GuestCreateFixtures.viewer)\"]}"
            .utf8),
      ]
      for body in bodies {
        var changed = patch
        changed.httpBody = body
        invalid.append(changed)
      }
      var deleteBody = delete
      deleteBody.httpBody = Data()
      invalid.append(deleteBody)
      var deleteContentType = delete
      deleteContentType.setValue("application/json", forHTTPHeaderField: "Content-Type")
      invalid.append(deleteContentType)
      var patchNoType = patch
      patchNoType.setValue(nil, forHTTPHeaderField: "Content-Type")
      invalid.append(patchNoType)
      for request in invalid {
        do {
          _ = try await transport(server).send(request, maximumResponseBytes: 32)
          XCTFail("Unadmitted guest mutation reached Foundation")
        } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      }
      let recorded = FavoriteActionProtocol.state.withLock {
        $0.requests.filter { $0.url == patch.url }
      }
      XCTAssertTrue(recorded.isEmpty)
    }

    func testRedirectsAndPartialOrOversizedResponsesAreRefusedWithoutReplay() async throws {
      for update in [true, false] {
        for foreign in [false, true] {
          let server = serverURL()
          let source = try request(server, update: update)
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
          let source = try request(server, update: update)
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
    }

    func testNativeCancellationAndErrorsDoNotRetryOrRetainPrivateTransportDetails() async throws {
      for update in [true, false] {
        let server = serverURL()
        let source = try request(server, update: update)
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
          XCTFail("Cancelled request succeeded")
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
        let recorded = FavoriteActionProtocol.state.withLock {
          $0.requests.filter { $0.url == source.url }
        }
        XCTAssertEqual(recorded.count, 2)
      }
    }

    private func serverURL() -> URL {
      URL(string: "https://guest-mutate.example.test/install/\(UUID().uuidString)")!
    }
    private func transport(_ server: URL) -> GuestPermissionMutationTransport {
      GuestPermissionMutationTransport(
        server: server, testProtocolClass: FavoriteActionProtocol.self)
    }
    private func request(_ server: URL, update: Bool) throws -> URLRequest {
      try GuestPermissionMutationPolicy.request(
        server: server, driveID: "drive/a?b#c", itemID: "item/%2e/ü", permissionID: "guest/%2e/ü?#",
        draft: update ? GuestMutationFixtures.draft : nil, credential: .bearer("fixture-only"))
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
