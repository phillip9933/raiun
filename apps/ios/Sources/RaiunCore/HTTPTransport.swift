import Foundation

public struct HTTPResponse: Sendable {
    public let status: Int
    public let body: Data
    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse
}

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// No cookie store, credential store, disk cache, redirects or background session.
public struct URLSessionTransport: HTTPTransport {
    #if DEBUG
    private let testProtocolClasses: [AnyClass]
    #endif

    public init() {
        #if DEBUG
        testProtocolClasses = []
        #endif
    }

    #if DEBUG
    // DEV-LIMIT(IOS-003): Only tests supply URLProtocol fixtures; absent from Release.
    init(testProtocolClass: AnyClass) {
        testProtocolClasses = [testProtocolClass]
    }
    #endif

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 90
        #if DEBUG
        if !testProtocolClasses.isEmpty { configuration.protocolClasses = testProtocolClasses }
        #endif
        return URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
    }

    public func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
        guard let url = request.url, maximumResponseBytes > 0 else { throw CloudError.invalidEndpoint }
        try EndpointPolicy.validate(url, allowQuery: true)
        try Task.checkCancellation()
        // Explicit invalidation releases URLSession's retained delegate and cancels an unread body.
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
            guard response.expectedContentLength <= Int64(maximumResponseBytes) else {
                throw CloudError.responseTooLarge
            }
            var body = Data()
            for try await byte in bytes {
                if body.count.isMultiple(of: 4_096) { try Task.checkCancellation() }
                guard body.count < maximumResponseBytes else { throw CloudError.responseTooLarge }
                body.append(byte)
            }
            try Task.checkCancellation()
            return HTTPResponse(status: http.statusCode, body: body)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CloudError {
            throw error
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            // Foundation errors can embed private URLs. Keep that context out of UI and logs.
            throw CloudError.network
        }
    }
}
