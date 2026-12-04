#if DEBUG
  import Foundation
  import Synchronization
  import XCTest

  @testable import RaiunCore

  private struct UploadProtocolFixture: Sendable {
    enum Reply: Sendable {
      case body(status: Int, headers: [String: String], chunks: [Data], finish: Bool)
      case redirect(URL)
    }
    let reply: Reply
    let started: @Sendable () -> Void
    let stopped: @Sendable () -> Void
  }

  private struct UploadProtocolState {
    var fixtures: [URL: UploadProtocolFixture] = [:]
    var requests: [URLRequest] = []
    var stopped: Set<URL> = []
  }

  // Foundation invokes callbacks on different threads. Each test owns unique URLs;
  // all mutable fixture data is protected by this mutex.
  private final class UploadAdapterURLProtocol: URLProtocol, @unchecked Sendable {
    static let state = Mutex(UploadProtocolState())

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
      case .body(let status, let headers, let chunks, let finish):
        guard
          let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
        else {
          client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
          return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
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
        // A refused redirect retains this response. Complete its empty body so
        // refusal does not leave an open fixture stream.
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
      }
    }

    override func stopLoading() {
      guard let url = request.url else { return }
      let stopped = Self.state.withLock { state -> (@Sendable () -> Void)? in
        guard state.stopped.insert(url).inserted else { return nil }
        return state.fixtures[url]?.stopped
      }
      stopped?()
    }
  }

  /// URLProtocol exercises Foundation callbacks, not delivery of the from-file body.
  @MainActor
  final class FileUploadTransportTests: XCTestCase {
    func testNativeUploadAdapterReturnsCompletedBoundedResponse() async throws {
      let url = fixtureURL()
      install(
        url,
        reply: .body(
          status: 201, headers: ["Content-Length": "4"],
          chunks: [Data("ab".utf8), Data("cd".utf8)], finish: true))
      let source = try preparedSource()
      let response = try await adapter().upload(
        request(url), from: source, maximumResponseBytes: 8)

      XCTAssertEqual(response.url, url)
      XCTAssertEqual(response.status, 201)
      XCTAssertEqual(response.receivedBytes, 4)
      let captured = requests(to: url)
      XCTAssertEqual(captured.count, 1)
      XCTAssertEqual(captured[0].httpMethod, "PUT")
      XCTAssertEqual(captured[0].value(forHTTPHeaderField: "If-Match"), "\"synthetic-version\"")
      XCTAssertEqual(try Data(contentsOf: source), Data("synthetic file".utf8))
    }

    func testNativeUploadChecksAdmissionBeforeResumingTask() async throws {
      let url = fixtureURL()
      install(url, reply: .body(status: 201, headers: [:], chunks: [], finish: true))
      let source = try preparedSource()
      let request = request(url)
      let transport = adapter()
      do {
        _ = try await transport.upload(
          request, from: source, maximumResponseBytes: 8,
          start: { throw CancellationError() }, progress: { _ in })
        XCTFail("A refused start reached the server.")
      } catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertTrue(requests(to: url).isEmpty)

      let response = try await transport.upload(
        request, from: source, maximumResponseBytes: 8,
        start: { XCTAssertTrue(self.requests(to: url).isEmpty) }, progress: { _ in })
      XCTAssertEqual(response.status, 201)
      XCTAssertEqual(requests(to: url).count, 1)
    }

    func testNativeUploadAdapterRejectsDeclaredResponseOverflow() async throws {
      let url = fixtureURL()
      // No body is delivered: this must fail the declared-length check, rather
      // than relying on the chunk counter to detect overflow later.
      install(
        url,
        reply: .body(
          status: 201, headers: ["Content-Length": "9"], chunks: [], finish: true))
      do {
        _ = try await adapter().upload(
          request(url), from: preparedSource(), maximumResponseBytes: 8)
        XCTFail("Oversized declared response accepted")
      } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
    }

    func testNativeUploadAdapterRejectsUnknownLengthChunkedResponseOverflow() async throws {
      let url = fixtureURL()
      install(
        url,
        reply: .body(
          status: 201, headers: [:],
          chunks: [Data(repeating: 65, count: 3), Data(repeating: 66, count: 6)], finish: true))
      do {
        _ = try await adapter().upload(
          request(url), from: preparedSource(), maximumResponseBytes: 8)
        XCTFail("Oversized streamed response accepted")
      } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
    }

    func testNativeUploadAdapterCancellationStopsURLProtocolAndPreservesSource() async throws {
      let url = fixtureURL()
      let started = expectation(description: "Upload request started")
      let stopped = expectation(description: "Cancelled upload stopped URLProtocol")
      install(
        url, reply: .body(status: 201, headers: [:], chunks: [], finish: false),
        started: { started.fulfill() }, stopped: { stopped.fulfill() })
      let source = try preparedSource()
      let request = request(url)
      let transport = adapter()
      let operation = Task {
        try await transport.upload(request, from: source, maximumResponseBytes: 8)
      }
      let startedResult = await XCTWaiter().fulfillment(of: [started], timeout: 3)
      XCTAssertEqual(startedResult, .completed)
      operation.cancel()
      do {
        _ = try await operation.value
        XCTFail("Cancelled native upload succeeded")
      } catch { XCTAssertTrue(error is CancellationError) }
      let stoppedResult = await XCTWaiter().fulfillment(of: [stopped], timeout: 3)
      XCTAssertEqual(stoppedResult, .completed)
      XCTAssertEqual(try Data(contentsOf: source), Data("synthetic file".utf8))
    }

    func testNativeUploadAdapterRefusesRedirectBeforeDestinationRequest() async throws {
      let source = fixtureURL()
      let destination = fixtureURL(host: "other.example.test")
      install(source, reply: .redirect(destination))
      install(destination, reply: .body(status: 201, headers: [:], chunks: [], finish: true))
      do {
        _ = try await adapter().upload(
          request(source), from: preparedSource(), maximumResponseBytes: 8)
        XCTFail("Redirected upload accepted")
      } catch { XCTAssertEqual(error as? CloudError, .http(302)) }
      XCTAssertEqual(requests(to: source).count, 1)
      XCTAssertTrue(requests(to: destination).isEmpty)
    }

    func testUploadRedirectFixtureFollowsWithDefaultFoundationPolicy() async throws {
      let source = fixtureURL()
      let destination = fixtureURL(host: "other.example.test")
      install(source, reply: .redirect(destination))
      install(
        destination,
        reply: .body(
          status: 201, headers: ["Content-Length": "2"], chunks: [Data("ok".utf8)], finish: true))
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [UploadAdapterURLProtocol.self]
      configuration.httpCookieStorage = nil
      configuration.urlCredentialStorage = nil
      configuration.urlCache = nil
      configuration.timeoutIntervalForRequest = 3
      configuration.timeoutIntervalForResource = 5
      let session = URLSession(configuration: configuration)
      defer { session.invalidateAndCancel() }

      let (body, response) = try await session.upload(
        for: request(source), fromFile: preparedSource())
      XCTAssertEqual(response.url, destination)
      XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201)
      XCTAssertEqual(body, Data("ok".utf8))
      XCTAssertEqual(requests(to: destination).count, 1)
    }

    private func adapter() -> URLSessionFileUploadTransport {
      URLSessionFileUploadTransport(testProtocolClass: UploadAdapterURLProtocol.self)
    }

    private func request(_ url: URL) -> URLRequest {
      var request = URLRequest(url: url)
      request.httpMethod = "PUT"
      request.setValue(
        String(Data("synthetic file".utf8).count), forHTTPHeaderField: "Content-Length")
      request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
      request.setValue("Bearer synthetic-token", forHTTPHeaderField: "Authorization")
      request.setValue("\"synthetic-version\"", forHTTPHeaderField: "If-Match")
      return request
    }

    private func fixtureURL(host: String = "upload-adapter.example.test") -> URL {
      URL(string: "https://\(host)/\(UUID().uuidString)")!
    }

    private func requests(to url: URL) -> [URLRequest] {
      UploadAdapterURLProtocol.state.withLock { $0.requests.filter { $0.url == url } }
    }

    private func preparedSource() throws -> URL {
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let source = directory.appendingPathComponent("private-prepared-file")
      try Data("synthetic file".utf8).write(to: source)
      addTeardownBlock { try FileManager.default.removeItem(at: directory) }
      return source
    }

    private func install(
      _ url: URL, reply: UploadProtocolFixture.Reply,
      started: @escaping @Sendable () -> Void = {}, stopped: @escaping @Sendable () -> Void = {}
    ) {
      UploadAdapterURLProtocol.state.withLock {
        $0.fixtures[url] = UploadProtocolFixture(reply: reply, started: started, stopped: stopped)
      }
      addTeardownBlock {
        UploadAdapterURLProtocol.state.withLock { state in
          state.fixtures.removeValue(forKey: url)
          state.requests.removeAll { $0.url == url }
          state.stopped.remove(url)
        }
      }
    }
  }
#endif
