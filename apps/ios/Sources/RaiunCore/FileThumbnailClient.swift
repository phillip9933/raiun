import Foundation

/// A bounded server preview for an already admitted ordinary browser item.
/// A caller that can renew admission may retry a processing response once.
/// The caller retains account and browser scope throughout the read and decode.
public struct FileThumbnailClient: Sendable {
  public static let maximumBytes = 2 * 1_024 * 1_024
  static let maximumDimension = 512
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public static func supports(_ item: CloudItem) -> Bool {
    guard !item.isFolder, !item.isEncryptedBoundary else { return false }
    if item.listedFileType == .image || item.listedFileType == .video { return true }
    let suffix = item.url.pathExtension.lowercased()
    return [
      "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "tif", "tiff",
      "3gp", "avi", "m4v", "mkv", "mov", "mp4", "mpeg", "mpg", "webm",
    ].contains(suffix)
  }

  public func preview(
    for item: CloudItem, in space: CloudSpace, credential: AccessCredential,
    requireCurrentBeforeRetry: (@Sendable () async throws -> Void)? = nil
  ) async throws -> Data? {
    try Task.checkCancellation()
    guard Self.supports(item) else { return nil }
    var request = URLRequest(url: try Self.previewURL(for: item, in: space, server: account.server))
    request.httpMethod = "GET"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("image/*", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    var response = try await sendPreview(request)
    try Task.checkCancellation()
    if response.status == 425, let requireCurrentBeforeRetry {
      // OpenCloud can respond while a recent upload is still being processed.
      try await Task.sleep(for: .seconds(1))
      try await requireCurrentBeforeRetry()
      try Task.checkCancellation()
      response = try await sendPreview(request)
      try Task.checkCancellation()
    }
    if [204, 404, 415, 501].contains(response.status) { return nil }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil, !response.body.isEmpty else {
      throw CloudError.invalidResponse
    }
    guard response.body.count <= Self.maximumBytes else { throw CloudError.responseTooLarge }
    return response.body
  }

  static func previewURL(for item: CloudItem, in space: CloudSpace, server: URL) throws -> URL {
    guard Self.supports(item) else { throw CloudError.invalidEndpoint }
    let policy = try EndpointPolicy(server: server)
    try policy.resource(item.url, in: space.davRoot, allowRoot: false)
    guard var components = URLComponents(url: item.url, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    var query = [
      URLQueryItem(name: "preview", value: "1"),
      URLQueryItem(name: "x", value: "128"),
      URLQueryItem(name: "y", value: "128"),
      URLQueryItem(name: "a", value: "1"),
      URLQueryItem(name: "scalingup", value: "0"),
    ]
    let unreserved = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    if let version = try? OpenCloudClient.strongETag(item.etag),
      let encoded = String(version.dropFirst().dropLast()).addingPercentEncoding(
        withAllowedCharacters: unreserved)
    {
      query.append(URLQueryItem(name: "c", value: encoded))
    }
    components.percentEncodedQueryItems = query
    guard let url = components.url else { throw CloudError.invalidEndpoint }
    try policy.sameOrigin(url, allowQuery: true)
    return url
  }

  private func sendPreview(_ request: URLRequest) async throws -> HTTPResponse {
    do {
      return try await transport.send(request, maximumResponseBytes: Self.maximumBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
  }
}
