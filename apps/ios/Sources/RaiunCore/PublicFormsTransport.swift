import Foundation

struct PublicFormsTransport: HTTPTransport {
  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    #if canImport(Darwin)
      let configuration = URLSessionTransport.ephemeralConfiguration()
      configuration.httpAdditionalHeaders = [:]
      let session = URLSession(
        configuration: configuration, delegate: PublicFormSessionPolicy(), delegateQueue: nil)
      defer { session.invalidateAndCancel() }
      var request = request
      if let body = request.httpBody {
        // A single stream prevents retransmission after a redirect, challenge or lost reply.
        request.httpBody = nil
        request.httpBodyStream = InputStream(data: body)
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
      }
      try Task.checkCancellation()
      let (bytes, response) = try await session.bytes(for: request)
      guard let http = response as? HTTPURLResponse,
        http.value(forHTTPHeaderField: "Content-Range") == nil
      else { throw PublicFormsError.unavailable }
      guard http.statusCode == 200 || http.statusCode == 201 else {
        return HTTPResponse(status: http.statusCode, body: Data(), url: http.url)
      }
      let mime = http.value(forHTTPHeaderField: "Content-Type")?.split(separator: ";").first
      guard mime?.trimmingCharacters(in: .whitespaces).lowercased() == "application/json",
        response.expectedContentLength <= Int64(maximumResponseBytes)
      else { throw PublicFormsError.unavailable }
      var body = Data()
      for try await byte in bytes {
        if body.count.isMultiple(of: 4_096) { try Task.checkCancellation() }
        guard body.count < maximumResponseBytes else { throw PublicFormsError.unavailable }
        body.append(byte)
      }
      try Task.checkCancellation()
      return HTTPResponse(status: http.statusCode, body: body, url: http.url)
    #else
      throw PublicFormsError.unavailable
    #endif
  }
}

#if canImport(Darwin)
  private final class PublicFormSessionPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void
    ) {
      completionHandler(nil)
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, needNewBodyStreamFrom offset: Int64,
      completionHandler: @escaping @Sendable (InputStream?) -> Void
    ) {
      completionHandler(nil)
    }

    func urlSession(
      _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
      completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?)
        -> Void
    ) {
      answer(challenge, completionHandler)
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
      completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?)
        -> Void
    ) {
      answer(challenge, completionHandler)
    }

    private func answer(
      _ challenge: URLAuthenticationChallenge,
      _ completion: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
      if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
        completion(.performDefaultHandling, nil)
      } else {
        completion(.cancelAuthenticationChallenge, nil)
      }
    }
  }
#endif
