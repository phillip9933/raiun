#if DEBUG
  import Foundation
  import Synchronization
  import XCTest
  @testable import RaiunCore

  private struct ProtocolFixture: Sendable {
    enum Reply: Sendable {
      case body(status: Int, headers: [String: String], data: Data, finish: Bool)
      case redirect(URL)
    }
    let reply: Reply
    let started: @Sendable () -> Void
    let stopped: @Sendable () -> Void
  }

  private struct ProtocolState {
    var fixtures: [URL: ProtocolFixture] = [:]
    var requests: [URLRequest] = []
  }

  // URLProtocol callbacks may arrive on different threads. Mutable fixture state is
  // protected by a mutex, and instances have no additional mutable state.
  private final class AdapterURLProtocol: URLProtocol, @unchecked Sendable {
    static let state = Mutex(ProtocolState())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      guard let url = request.url else {
        client?.urlProtocol(self, didFailWithError: URLError(.badURL))
        return
      }
      let fixture = Self.state.withLock { state in
        state.requests.append(request)
        return state.fixtures[url]
      }
      guard let fixture else {
        client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
        return
      }
      fixture.started()
      switch fixture.reply {
      case .body(let status, let headers, let data, let finish):
        guard
          let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
        else {
          client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
          return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        if finish { client?.urlProtocolDidFinishLoading(self) }
      case .redirect(let destination):
        guard
          let response = HTTPURLResponse(
            url: url, statusCode: 302, httpVersion: "HTTP/1.1",
            headerFields: ["Location": destination.absoluteString, "Content-Length": "0"])
        else {
          client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
          return
        }
        var redirected = request
        redirected.url = destination
        client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
        // Refusing a redirect retains the original response. Its empty body still
        // needs a response and end-of-load notification instead of an open stream.
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
      }
    }

    override func stopLoading() {
      guard let url = request.url else { return }
      let stopped = Self.state.withLock { $0.fixtures[url]?.stopped }
      stopped?()
    }
  }

  @MainActor
  final class HTTPTransportTests: XCTestCase {
    func testRealAdapterReturnsBodyAndDoesNotPersistCookiesBetweenSessions() async throws {
      let first = fixtureURL()
      let second = fixtureURL()
      install(
        first,
        reply: .body(
          status: 200, headers: ["Set-Cookie": "synthetic=value; Secure"], data: Data("first".utf8),
          finish: true))
      install(
        second, reply: .body(status: 200, headers: [:], data: Data("second".utf8), finish: true))
      let transport = URLSessionTransport(testProtocolClass: AdapterURLProtocol.self)
      let response = try await transport.send(URLRequest(url: first), maximumResponseBytes: 32)
      XCTAssertEqual(response.status, 200)
      XCTAssertEqual(response.url, first)
      XCTAssertEqual(response.body, Data("first".utf8))
      let next = try await transport.send(URLRequest(url: second), maximumResponseBytes: 32)
      XCTAssertEqual(next.body, Data("second".utf8))
      let secondRequest = AdapterURLProtocol.state.withLock {
        $0.requests.first { $0.url == second }
      }
      XCTAssertNotNil(secondRequest)
      XCTAssertNil(secondRequest?.value(forHTTPHeaderField: "Cookie"))
    }

    func testRealAdapterRejectsCompletedResponseBeyondByteLimit() async throws {
      let url = fixtureURL()
      // A tiny custom-protocol body need not flush AsyncBytes before EOF. Complete
      // the response, omit Content-Length, and exercise the adapter's byte counter.
      install(
        url,
        reply: .body(status: 200, headers: [:], data: Data(repeating: 65, count: 9), finish: true))
      do {
        _ = try await URLSessionTransport(testProtocolClass: AdapterURLProtocol.self).send(
          URLRequest(url: url), maximumResponseBytes: 8)
        XCTFail("Oversized response accepted")
      } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
    }

    func testHeadCanAdvertiseALargeFileWithoutReceivingItsBody() async throws {
      let url = fixtureURL()
      install(
        url,
        reply: .body(
          status: 200, headers: ["Content-Length": "1048576"], data: Data(), finish: true))
      var request = URLRequest(url: url)
      request.httpMethod = "HEAD"
      let response = try await URLSessionTransport(testProtocolClass: AdapterURLProtocol.self)
        .send(request, maximumResponseBytes: 32)
      XCTAssertEqual(response.status, 200)
      XCTAssertEqual(response.url, url)
      XCTAssertTrue(response.body.isEmpty)
    }

    func testRealAdapterExposesOnlyCaseInsensitiveBoundedContentRange() async throws {
      let url = fixtureURL()
      install(
        url,
        reply: .body(
          status: 207,
          headers: ["cOnTeNt-RaNgE": "items 0-0/1", "Set-Cookie": "synthetic=value; Secure"],
          data: Data("inventory".utf8), finish: true))
      let response = try await URLSessionTransport(testProtocolClass: AdapterURLProtocol.self).send(
        URLRequest(url: url), maximumResponseBytes: 32)
      XCTAssertEqual(response.contentRange, "items 0-0/1")
      XCTAssertEqual(response.body, Data("inventory".utf8))
      XCTAssertNil(HTTPResponse(status: 200, body: Data()).contentRange)
    }

    func testRealAdapterRejectsOversizedContentRangeInsteadOfDroppingIt() async throws {
      let url = fixtureURL()
      install(
        url,
        reply: .body(
          status: 207, headers: ["Content-Range": String(repeating: "a", count: 257)],
          data: Data(), finish: true))
      do {
        _ = try await URLSessionTransport(testProtocolClass: AdapterURLProtocol.self).send(
          URLRequest(url: url), maximumResponseBytes: 32)
        XCTFail("Invalid response metadata must fail rather than become a missing header.")
      } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
      let requests = AdapterURLProtocol.state.withLock { $0.requests.filter { $0.url == url } }
      XCTAssertEqual(requests.count, 1)
    }

    func testRealAdapterPreservesCancellationAndStopsRequest() async throws {
      let url = fixtureURL()
      let started = expectation(description: "Response started")
      let stopped = expectation(description: "Cancelled request stopped")
      install(
        url, reply: .body(status: 200, headers: [:], data: Data(), finish: false),
        started: { started.fulfill() }, stopped: { stopped.fulfill() })
      let task = Task {
        try await URLSessionTransport(testProtocolClass: AdapterURLProtocol.self).send(
          URLRequest(url: url), maximumResponseBytes: 8)
      }
      let startedResult = await XCTWaiter().fulfillment(of: [started], timeout: 3)
      XCTAssertEqual(startedResult, .completed)
      task.cancel()
      do {
        _ = try await task.value
        XCTFail("Cancelled request succeeded")
      } catch { XCTAssertTrue(error is CancellationError) }
      let stoppedResult = await XCTWaiter().fulfillment(of: [stopped], timeout: 3)
      XCTAssertEqual(stoppedResult, .completed)
    }

    func testRealAdapterRefusesRedirectBeforeCredentialsReachDestination() async throws {
      let source = fixtureURL()
      let destination = URL(string: "https://other.example.test/\(UUID().uuidString)")!
      install(source, reply: .redirect(destination))
      install(
        destination,
        reply: .body(status: 200, headers: [:], data: Data("unexpected".utf8), finish: true))
      var request = URLRequest(url: source)
      request.setValue("Bearer synthetic-token", forHTTPHeaderField: "Authorization")
      let response = try await URLSessionTransport(testProtocolClass: AdapterURLProtocol.self).send(
        request, maximumResponseBytes: 32)
      XCTAssertEqual(response.status, 302)
      let destinations = AdapterURLProtocol.state.withLock {
        $0.requests.filter { $0.url == destination }
      }
      XCTAssertTrue(destinations.isEmpty)
    }

    func testRedirectFixtureReachesDestinationWithDefaultFoundationPolicy() async throws {
      let source = fixtureURL()
      let destination = URL(string: "https://other.example.test/\(UUID().uuidString)")!
      install(source, reply: .redirect(destination))
      install(
        destination,
        reply: .body(status: 200, headers: [:], data: Data("destination".utf8), finish: true))
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [AdapterURLProtocol.self]
      configuration.urlCredentialStorage = nil
      configuration.urlCache = nil
      configuration.timeoutIntervalForRequest = 3
      configuration.timeoutIntervalForResource = 5
      let session = URLSession(configuration: configuration)
      defer { session.invalidateAndCancel() }

      // This control uses Foundation's real redirect machinery. The fixture must
      // follow when permitted, so the production no-follow assertion is meaningful.
      let (body, response) = try await session.data(for: URLRequest(url: source))
      XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
      XCTAssertEqual(response.url, destination)
      XCTAssertEqual(body, Data("destination".utf8))
      let destinations = AdapterURLProtocol.state.withLock {
        $0.requests.filter { $0.url == destination }
      }
      XCTAssertEqual(destinations.count, 1)
    }

    private func fixtureURL() -> URL {
      URL(string: "https://adapter.example.test/\(UUID().uuidString)")!
    }

    private func install(
      _ url: URL, reply: ProtocolFixture.Reply,
      started: @escaping @Sendable () -> Void = {}, stopped: @escaping @Sendable () -> Void = {}
    ) {
      AdapterURLProtocol.state.withLock {
        $0.fixtures[url] = ProtocolFixture(reply: reply, started: started, stopped: stopped)
      }
      addTeardownBlock {
        AdapterURLProtocol.state.withLock { state in
          state.fixtures.removeValue(forKey: url)
          state.requests.removeAll { $0.url == url }
        }
      }
    }
  }
#endif
