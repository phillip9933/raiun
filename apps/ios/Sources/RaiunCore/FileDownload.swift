import Darwin
import Foundation

public struct FileDownloadMetadata: Sendable {
  public let url: URL
  public let status: Int
  public let headers: [String: String]

  public init(url: URL, status: Int, headers: [String: String]) {
    self.url = url
    self.status = status
    self.headers = headers
  }

  func header(_ name: String) throws -> String? {
    let values = headers.filter { $0.key.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    guard values.count <= 1 else { throw FileDownloadError.invalidResponse }
    return values.first
  }
}

/// The adapter validates headers before delivering bounded, sequential body chunks.
public protocol FileDownloadTransport: Sendable {
  func receive(
    _ request: URLRequest,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void) async throws
}

private final class DownloadRedirectPolicy: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

public struct URLSessionFileDownloadTransport: FileDownloadTransport {
  private static let chunkBytes = 64 * 1_024

  public init() {}

  private static func makeSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 3_600
    return URLSession(
      configuration: configuration, delegate: DownloadRedirectPolicy(), delegateQueue: nil)
  }

  public func receive(
    _ request: URLRequest,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    guard let url = request.url else { throw FileDownloadError.invalidRequest }
    try EndpointPolicy.validate(url)
    try Task.checkCancellation()
    let session = Self.makeSession()
    defer { session.invalidateAndCancel() }
    try await Self.receive(request, over: session, validate: validate, consume: consume)
  }

  static func receive(
    _ request: URLRequest, over session: URLSession,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    let (bytes, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse, let finalURL = http.url else {
      throw FileDownloadError.invalidResponse
    }
    var headers: [String: String] = [:]
    for (key, value) in http.allHeaderFields {
      guard let name = key as? String, let text = value as? String else {
        throw FileDownloadError.invalidResponse
      }
      headers[name] = text
    }
    try await validate(
      FileDownloadMetadata(url: finalURL, status: http.statusCode, headers: headers))
    var chunk = Data()
    chunk.reserveCapacity(Self.chunkBytes)
    for try await byte in bytes {
      if chunk.count.isMultiple(of: 4_096) { try Task.checkCancellation() }
      chunk.append(byte)
      if chunk.count == Self.chunkBytes {
        try await consume(chunk)
        chunk.removeAll(keepingCapacity: true)
      }
    }
    if !chunk.isEmpty { try await consume(chunk) }
    try Task.checkCancellation()
  }
}

public enum FileDownloadError: Error, Equatable, LocalizedError, Sendable {
  case invalidRequest, invalidResponse, versionMismatch, sizeMismatch, unexpectedEncoding
  case destinationExists, localStorage, cleanupFailed

  public var errorDescription: String? {
    switch self {
    case .invalidRequest: "Refresh this file before downloading it."
    case .invalidResponse: "The server returned an invalid download response."
    case .versionMismatch: "This file changed. Refresh and download it again."
    case .sizeMismatch: "The download did not match the expected file size."
    case .unexpectedEncoding: "The server returned an unsupported file encoding."
    case .destinationExists: "A file already exists at this destination."
    case .localStorage:
      "The file could not be saved. Check available storage and unlock your device."
    case .cleanupFailed: "The incomplete download could not be removed from private storage."
    }
  }
}

/// Foreground ordinary-file download. The caller supplies an account-owned private directory.
/// The destination is published without replacement only after response and byte-count checks.
public struct FileDownloader: Sendable {
  private let transport: any FileDownloadTransport

  public init(transport: any FileDownloadTransport = URLSessionFileDownloadTransport()) {
    self.transport = transport
  }

  public func download(
    request: URLRequest, expectedETag: String, expectedLength: Int64,
    destination: URL,
    progress: @escaping @Sendable (Int64, Int64) async -> Void = { _, _ in }
  ) async throws -> URL {
    try await download(
      request: request, expectedETag: expectedETag, expectedLength: expectedLength,
      destination: destination, responseAccepted: {}, progress: progress)
  }

  public func download(
    request: URLRequest, expectedETag: String, expectedLength: Int64,
    destination: URL, responseAccepted: @Sendable () async throws -> Void,
    progress: @escaping @Sendable (Int64, Int64) async -> Void = { _, _ in }
  ) async throws -> URL {
    let source = try Self.validateRequest(
      request, expectedETag: expectedETag, expectedLength: expectedLength)
    try Task.checkCancellation()
    let staging = try DownloadStagingFile(destination: destination, expectedLength: expectedLength)
    do {
      try await transport.receive(
        request,
        validate: { metadata in
          try Self.validate(
            metadata, source: source, expectedETag: expectedETag, expectedLength: expectedLength)
          try await staging.acceptResponse()
          try await responseAccepted()
        },
        consume: { chunk in
          try Task.checkCancellation()
          let received = try await staging.append(chunk)
          await progress(received, expectedLength)
        })
      try Task.checkCancellation()
      return try await staging.publish()
    } catch {
      do { try await staging.cleanup() } catch { throw FileDownloadError.cleanupFailed }
      if error is CancellationError || (error as? URLError)?.code == .cancelled {
        throw CancellationError()
      }
      if let failure = error as? FileDownloadError { throw failure }
      if let failure = error as? CloudError { throw failure }
      throw CloudError.network
    }
  }

  static func validateRequest(
    _ request: URLRequest, expectedETag: String, expectedLength: Int64
  ) throws -> URL {
    guard let source = request.url, request.httpMethod == "GET", expectedLength >= 0,
      request.httpBody == nil, request.httpBodyStream == nil,
      request.value(forHTTPHeaderField: "Cookie") == nil,
      request.value(forHTTPHeaderField: "Range") == nil,
      let condition = request.value(forHTTPHeaderField: "If-Match"),
      condition.utf8.elementsEqual(expectedETag.utf8),
      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity"
    else {
      throw FileDownloadError.invalidRequest
    }
    _ = try OpenCloudClient.strongETag(expectedETag)
    let policy = try EndpointPolicy(server: source)
    try policy.refuseVault(source)
    return source
  }

  static func validate(
    _ metadata: FileDownloadMetadata, source: URL,
    expectedETag: String, expectedLength: Int64
  ) throws {
    try Task.checkCancellation()
    let policy = try EndpointPolicy(server: source)
    try policy.sameOrigin(metadata.url)
    guard metadata.url.path.utf8.elementsEqual(source.path.utf8) else {
      throw FileDownloadError.invalidResponse
    }
    guard metadata.status == 200 else { throw CloudError.http(metadata.status) }
    guard let version = try metadata.header("ETag"),
      version.utf8.elementsEqual(expectedETag.utf8)
    else {
      throw FileDownloadError.versionMismatch
    }
    if let encoding = try metadata.header("Content-Encoding"), encoding.lowercased() != "identity" {
      throw FileDownloadError.unexpectedEncoding
    }
    guard try metadata.header("Content-Range") == nil else {
      throw FileDownloadError.invalidResponse
    }
    if let length = try metadata.header("Content-Length") {
      guard !length.isEmpty, length.utf8.allSatisfy({ (48...57).contains($0) }),
        Int64(length) == expectedLength
      else { throw FileDownloadError.sizeMismatch }
    }
  }
}

private actor DownloadStagingFile {
  private let partial: URL
  private let destination: URL
  private let expectedLength: Int64
  private var received: Int64 = 0
  private var handle: FileHandle?
  private var responseAccepted = false

  init(destination: URL, expectedLength: Int64) throws {
    guard destination.isFileURL, destination.query == nil, destination.fragment == nil,
      destination.host == nil || destination.host == "" || destination.host == "localhost",
      !destination.hasDirectoryPath, !destination.lastPathComponent.isEmpty
    else {
      throw FileDownloadError.localStorage
    }
    let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
      .standardizedFileURL
    let finalURL = parent.appendingPathComponent(destination.lastPathComponent)
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &directory),
      directory.boolValue
    else {
      throw FileDownloadError.localStorage
    }
    guard !FileManager.default.fileExists(atPath: finalURL.path) else {
      throw FileDownloadError.destinationExists
    }
    let partial = parent.appendingPathComponent(".raiun-download-\(UUID().uuidString).partial")
    let descriptor = Darwin.open(
      partial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
    guard descriptor >= 0 else { throw FileDownloadError.localStorage }
    #if os(iOS)
      do {
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: partial.path)
      } catch {
        let closed = Darwin.close(descriptor) == 0
        let removed = Darwin.unlink(partial.path) == 0
        if !closed || !removed { throw FileDownloadError.cleanupFailed }
        throw FileDownloadError.localStorage
      }
    #endif
    self.partial = partial
    self.destination = finalURL
    self.expectedLength = expectedLength
    self.handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
  }

  func acceptResponse() throws {
    guard !responseAccepted else { throw FileDownloadError.invalidResponse }
    responseAccepted = true
  }

  func append(_ chunk: Data) throws -> Int64 {
    guard responseAccepted else { throw FileDownloadError.invalidResponse }
    guard let handle, received <= expectedLength, Int64(chunk.count) <= expectedLength - received
    else {
      throw FileDownloadError.sizeMismatch
    }
    do { try handle.write(contentsOf: chunk) } catch { throw FileDownloadError.localStorage }
    received += Int64(chunk.count)
    return received
  }

  func publish() throws -> URL {
    try Task.checkCancellation()
    guard responseAccepted else { throw FileDownloadError.invalidResponse }
    guard received == expectedLength, let handle else { throw FileDownloadError.sizeMismatch }
    do {
      try handle.synchronize()
      try handle.close()
      self.handle = nil
    } catch { throw FileDownloadError.localStorage }
    try Task.checkCancellation()
    // link() atomically refuses an existing destination, including a racing create/symlink.
    guard Darwin.link(partial.path, destination.path) == 0 else {
      throw errno == EEXIST ? FileDownloadError.destinationExists : FileDownloadError.localStorage
    }
    guard Darwin.unlink(partial.path) == 0 else {
      Darwin.unlink(destination.path)
      throw FileDownloadError.cleanupFailed
    }
    return destination
  }

  func cleanup() throws {
    var failed = false
    if let handle {
      do { try handle.close() } catch { failed = true }
      self.handle = nil
    }
    if Darwin.unlink(partial.path) != 0 && errno != ENOENT { failed = true }
    if failed { throw FileDownloadError.cleanupFailed }
  }
}
