import Foundation
import Synchronization

/// One reviewed Files operation. Its preflight and write share a connection choice.
public final class OrdinaryFileChangeTransport: HTTPTransport, FileUploadTransport {
  public enum WriteError: Error, Equatable, Sendable {
    case alreadySubmitted, outcomeUncertain
  }

  public enum Change: Sendable {
    case createFolder
    case delete
    case move(to: URL, in: URL)
    case copy(to: URL, in: URL)
    case upload

    fileprivate var method: String {
      switch self {
      case .createFolder: "MKCOL"
      case .delete: "DELETE"
      case .move: "MOVE"
      case .copy: "COPY"
      case .upload: "PUT"
      }
    }
  }

  private let endpoint: EndpointPolicy
  private let change: Change
  private let target: URL
  private let root: URL
  private let route: WiFiRouteReadTransport?
  private let requireCurrent: @Sendable () async throws -> Void
  private let writeStarted = Mutex(false)

  /// True once dispatch began, even if the server response could not be verified.
  public var hasSubmitted: Bool { writeStarted.withLock { $0 } }

  public init(
    server: URL, change: Change, target: URL, spaceRoot: URL, route: WiFiRouteReadTransport?,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) throws {
    let endpoint = try EndpointPolicy(server: server)
    try endpoint.resource(target, in: spaceRoot, allowRoot: false)
    switch change {
    case .move(let destination, let root), .copy(let destination, let root):
      try endpoint.resource(destination, in: root, allowRoot: false)
    default: break
    }
    self.endpoint = endpoint
    self.change = change
    self.target = target
    root = spaceRoot
    self.route = route
    self.requireCurrent = requireCurrent
  }

  public func send(_ request: URLRequest, maximumResponseBytes: Int) async throws
    -> HTTPResponse
  {
    let writes = try validate(request)
    try await requireCurrent()
    if writes { try beginWrite() }
    do {
      let response: HTTPResponse
      if let route {
        response =
          if writes {
            try await route.sendOrdinaryFileChange(
              request, maximumResponseBytes: maximumResponseBytes)
          } else {
            try await route.send(request, maximumResponseBytes: maximumResponseBytes)
          }
      } else {
        response = try await URLSessionTransport().send(
          request, maximumResponseBytes: maximumResponseBytes)
      }
      try await requireCurrent()
      guard let returned = response.url, let requested = request.url, exact(returned, requested),
        !(300..<400).contains(response.status)
      else { throw CloudError.invalidResponse }
      return response
    } catch {
      if writes { throw WriteError.outcomeUncertain }
      throw error
    }
  }

  public func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int)
    async throws -> FileUploadResponse
  {
    try await upload(
      request, from: source, maximumResponseBytes: maximumResponseBytes, start: nil,
      progress: { _ in })
  }

  public func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse {
    try await upload(
      request, from: source, maximumResponseBytes: maximumResponseBytes, start: nil,
      progress: progress)
  }

  public func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    start: FileUploadStart?, progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse {
    let validated = try UploadRequest(request)
    guard case .upload = change, validated.createOnly, exact(validated.destination, target)
    else { throw FileUploadError.invalidRequest }
    try await requireCurrent()
    try beginWrite()
    let response: FileUploadResponse
    if let route {
      response = try await route.uploadOrdinaryFile(
        request, from: source, maximumResponseBytes: maximumResponseBytes,
        start: start, progress: progress)
    } else {
      response = try await URLSessionFileUploadTransport(singleUseAdmission: requireCurrent).upload(
        request, from: source, maximumResponseBytes: maximumResponseBytes,
        start: start, progress: progress)
    }
    try await requireCurrent()
    guard exact(response.url, validated.destination) else { throw FileUploadError.invalidResponse }
    return response
  }

  private func beginWrite() throws {
    try Task.checkCancellation()
    try writeStarted.withLock { submitted in
      guard !submitted else { throw WriteError.alreadySubmitted }
      submitted = true
    }
  }

  /// True only for the one bodyless DAV mutation, false for admitted preflight reads.
  func validate(_ request: URLRequest) throws -> Bool {
    guard let url = request.url, url.baseURL == nil, request.httpBodyStream == nil,
      ["Host", "Cookie", "Proxy-Authorization", "Range"].allSatisfy({
        request.value(forHTTPHeaderField: $0) == nil
      })
    else { throw CloudError.invalidEndpoint }
    if request.httpMethod == "PROPFIND" {
      try validateListing(request, url: url)
      return false
    }
    guard exact(url, target), request.httpBody == nil else { throw CloudError.invalidEndpoint }
    if case .upload = change, request.httpMethod == "HEAD" { return false }
    guard request.httpMethod == change.method, change.method != "PUT" else {
      throw CloudError.invalidEndpoint
    }
    switch change {
    case .move(let destination, _), .copy(let destination, _):
      guard
        request.value(forHTTPHeaderField: "Destination")?.utf8.elementsEqual(
          destination.absoluteString.utf8) == true,
        request.value(forHTTPHeaderField: "Overwrite") == "F",
        request.value(forHTTPHeaderField: "Depth") == "infinity"
      else { throw CloudError.invalidEndpoint }
      _ = try OpenCloudClient.strongETag(request.value(forHTTPHeaderField: "If-Match"))
    case .delete:
      _ = try OpenCloudClient.strongETag(request.value(forHTTPHeaderField: "If-Match"))
    case .createFolder, .upload: break
    }
    return true
  }

  private func validateListing(_ request: URLRequest, url: URL) throws {
    guard request.value(forHTTPHeaderField: "Content-Type") == "application/xml; charset=utf-8",
      let body = request.httpBody, (1...32_768).contains(body.count)
    else { throw CloudError.invalidEndpoint }
    let bounds: [(URL, URL)]
    switch change {
    case .createFolder, .upload:
      bounds = [(target.deletingLastPathComponent(), root)]
    case .delete:
      bounds = [(target, root)]
    case .move(let destination, let destinationRoot), .copy(let destination, let destinationRoot):
      bounds = [(target, root), (destination.deletingLastPathComponent(), destinationRoot)]
    }
    let scope = try FileBrowsingRequestScope(server: endpoint.server)
    for (folder, root) in bounds {
      if (try? endpoint.resource(url, in: root)) != nil,
        (try? scope.prepare(request, disallowsCellular: false, purpose: .folder(folder))) != nil
      {
        return
      }
    }
    throw CloudError.invalidEndpoint
  }

  private func exact(_ lhs: URL, _ rhs: URL) -> Bool {
    lhs.absoluteString.utf8.elementsEqual(rhs.absoluteString.utf8)
  }
}
