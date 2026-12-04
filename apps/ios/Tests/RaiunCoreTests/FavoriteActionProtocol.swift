#if DEBUG
  import Foundation
  import Synchronization

  struct FavoriteProtocolFixture: Sendable {
    enum Reply: Sendable {
      case body(Int, [String: String], Data, finish: Bool)
      case redirect(URL)
      case failure(URLError)
    }
    let reply: Reply
    let started: @Sendable () -> Void
    let stopped: @Sendable () -> Void
  }

  struct FavoriteProtocolState {
    var fixtures: [URL: FavoriteProtocolFixture] = [:]
    var requests: [URLRequest] = []
  }

  // Foundation invokes protocol callbacks on different threads. All shared state
  // is mutex-protected; instances contain no additional mutable state.
  final class FavoriteActionProtocol: URLProtocol, @unchecked Sendable {
    static let state = Mutex(FavoriteProtocolState())

    static func submittedBody(_ request: URLRequest) throws -> Data? {
      let limit = 1_024
      if let body = request.httpBody {
        guard body.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        return body
      }
      guard let stream = request.httpBodyStream else { return nil }
      stream.open()
      defer { stream.close() }
      var buffer = [UInt8](repeating: 0, count: limit + 1)
      var body = Data()
      while true {
        let count = stream.read(&buffer, maxLength: limit + 1)
        guard count >= 0 else { throw URLError(.cannotDecodeContentData) }
        guard body.count + count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        if count == 0 { return body }
        body.append(contentsOf: buffer.prefix(count))
      }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      guard let url = request.url else { return }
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
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        if finish { client?.urlProtocolDidFinishLoading(self) }
      case .redirect(let destination):
        guard
          let response = HTTPURLResponse(
            url: url, statusCode: 302, httpVersion: "HTTP/1.1",
            headerFields: ["Location": destination.absoluteString, "Content-Length": "0"])
        else { return }
        var redirected = request
        redirected.url = destination
        client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
        // A refused redirect must finish the original response, not hang its stream.
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
      case .failure(let error):
        client?.urlProtocol(self, didFailWithError: error)
      }
    }

    override func stopLoading() {
      guard let url = request.url else { return }
      let stopped = Self.state.withLock { $0.fixtures[url]?.stopped }
      stopped?()
    }
  }
#endif
