import Foundation

/// Fixed selected-ID DELETE only. Reuses the ordinary ephemeral, no-redirect transport.
public struct ServerNotificationDismissalTransport: HTTPTransport {
  private let server: URL
  private let base: URLSessionTransport

  public init(server: URL) {
    self.server = server
    base = URLSessionTransport()
  }

  #if DEBUG
    // DEV-LIMIT(IOS-003): Synthetic native URLProtocol tests; absent from Release.
    init(server: URL, testProtocolClass: AnyClass) {
      self.server = server
      base = URLSessionTransport(testProtocolClass: testProtocolClass)
    }
  #endif

  public func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    try ServerNotificationDismissalPolicy.admit(request, server: server)
    guard maximumResponseBytes > 0,
      maximumResponseBytes <= ServerNotificationDismissalPolicy.maximumResponseBytes
    else { throw CloudError.invalidResponse }
    return try await base.send(request, maximumResponseBytes: maximumResponseBytes)
  }
}
