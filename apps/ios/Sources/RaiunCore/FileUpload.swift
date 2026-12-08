import Darwin
import Foundation
import Synchronization

public struct FileUploadResponse: Sendable {
  public let url: URL
  public let status: Int
  public let receivedBytes: Int

  public init(url: URL, status: Int, receivedBytes: Int) {
    self.url = url
    self.status = status
    self.receivedBytes = receivedBytes
  }
}

/// Runs on the main actor immediately before the transport submits the PUT.
public typealias FileUploadStart = @MainActor @Sendable () throws -> Void

/// Upload adapters stream from the file and enforce the response limit while receiving it.
public protocol FileUploadTransport: Sendable {
  func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int)
    async throws -> FileUploadResponse

  func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse

  func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    start: FileUploadStart?, progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse
}

extension FileUploadTransport {
  public func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse {
    try await upload(request, from: source, maximumResponseBytes: maximumResponseBytes)
  }

  public func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    start: FileUploadStart?, progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse {
    guard start == nil else { throw FileUploadError.invalidRequest }
    return try await upload(
      request, from: source, maximumResponseBytes: maximumResponseBytes, progress: progress)
  }
}

public enum FileUploadError: Error, Equatable, Sendable, LocalizedError {
  case invalidRequest, invalidResponse, invalidSource, sourceChanged, sizeMismatch
  case destinationOccupied

  public var errorDescription: String? {
    switch self {
    case .invalidRequest: "Refresh the destination before uploading."
    case .invalidResponse: "The server returned an invalid upload response."
    case .invalidSource: "Prepare a private regular file before uploading."
    case .sourceChanged: "The source file changed. Check the server before trying again."
    case .sizeMismatch: "The source file size does not match the upload."
    case .destinationOccupied: "A file with this name already exists in the destination."
    }
  }
}

/// Foreground ordinary-file PUT, using a request from OpenCloudClient.uploadRequest.
/// The caller owns a private, immutable source until this operation finishes. These
/// metadata checks detect ordinary replacement/change; they cannot protect against
/// a hostile concurrent writer in this process or guarantee server-side atomicity.
/// A failure can follow a committed server write. No automatic retry or source deletion occurs.
public struct FileUploader: Sendable {
  private static let maximumResponseBytes = 64 * 1_024
  private let transport: any FileUploadTransport
  private let preflight: any HTTPTransport

  public init(
    transport: any FileUploadTransport = URLSessionFileUploadTransport(),
    preflight: any HTTPTransport = URLSessionTransport()
  ) {
    self.transport = transport
    self.preflight = preflight
  }

  public func upload(
    request: URLRequest, source: URL,
    checkAdmission: @escaping @Sendable () throws -> Void = {},
    willSubmit: @escaping @Sendable () -> Void = {},
    start: FileUploadStart? = nil,
    progress: @escaping @Sendable (FileUploadProgress) async -> Void = { _ in }
  ) async throws -> FileUploadResponse {
    let validated = try UploadRequest(request)
    let original = try UploadSource(source, expectedLength: validated.length)
    do {
      try Task.checkCancellation()
      try checkAdmission()
      if validated.createOnly,
        try await createDestinationIsOccupied(
          request, destination: validated.destination, checkAdmission: checkAdmission)
      {
        throw FileUploadError.destinationOccupied
      }
      try original.verify()
      try Task.checkCancellation()
      try checkAdmission()
      let checkedStart: FileUploadStart?
      if let start {
        checkedStart = {
          try checkAdmission()
          try start()
          try Task.checkCancellation()
          willSubmit()
        }
      } else {
        // Record that the PUT may be submitted before calling the transport.
        willSubmit()
        checkedStart = nil
      }
      let response = try await transport.upload(
        request, from: original.url, maximumResponseBytes: Self.maximumResponseBytes,
        start: checkedStart, progress: progress)
      try Task.checkCancellation()
      try original.verify()
      try validated.validate(response, maximumResponseBytes: Self.maximumResponseBytes)
      return response
    } catch {
      if error is CancellationError || (error as? URLError)?.code == .cancelled {
        throw CancellationError()
      }
      if let error = error as? FileUploadError { throw error }
      if let error = error as? CloudError { throw error }
      throw CloudError.network
    }
  }

  /// Read-only check for a foreground confirmation. The eventual upload checks again.
  public func createDestinationIsOccupied(_ request: URLRequest) async throws -> Bool {
    let validated = try UploadRequest(request)
    guard validated.createOnly else { throw FileUploadError.invalidRequest }
    return try await createDestinationIsOccupied(request, destination: validated.destination)
  }

  private func createDestinationIsOccupied(
    _ request: URLRequest, destination: URL, checkAdmission: @Sendable () throws -> Void = {}
  ) async throws -> Bool {
    try Task.checkCancellation()
    var head = request
    head.httpMethod = "HEAD"
    for field in ["Content-Length", "Content-Type", "If-None-Match"] {
      head.setValue(nil, forHTTPHeaderField: field)
    }
    head.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
    let response = try await preflight.send(head, maximumResponseBytes: Self.maximumResponseBytes)
    guard let responseURL = response.url,
      responseURL.absoluteString.utf8.elementsEqual(destination.absoluteString.utf8),
      response.contentRange == nil
    else { throw FileUploadError.invalidResponse }
    guard response.body.count <= Self.maximumResponseBytes else {
      throw CloudError.responseTooLarge
    }
    guard response.body.isEmpty else { throw FileUploadError.invalidResponse }
    try Task.checkCancellation()
    try checkAdmission()
    switch response.status {
    case 404: return false
    case 200, 204: return true
    default: throw CloudError.http(response.status)
    }
  }
}

private struct UploadRequest {
  let destination: URL
  let length: Int64
  let createOnly: Bool

  init(_ request: URLRequest) throws {
    guard let destination = request.url, request.httpMethod == "PUT",
      request.httpBody == nil, request.httpBodyStream == nil,
      let rawLength = request.value(forHTTPHeaderField: "Content-Length"),
      let length = Int64(rawLength), length >= 0, rawLength == String(length),
      let type = request.value(forHTTPHeaderField: "Content-Type"), !type.isEmpty,
      let authorization = request.value(forHTTPHeaderField: "Authorization"),
      authorization.hasPrefix("Bearer ") || authorization.hasPrefix("Basic "),
      ![type, authorization].contains(where: { value in
        value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      }),
      [
        "Cookie", "Host", "Proxy-Authorization", "Range", "Content-Range", "Content-Encoding",
        "Transfer-Encoding",
      ].allSatisfy({ request.value(forHTTPHeaderField: $0) == nil })
    else { throw FileUploadError.invalidRequest }
    let policy = try EndpointPolicy(server: destination)
    try policy.refuseVault(destination)
    let match = request.value(forHTTPHeaderField: "If-Match")
    let absent = request.value(forHTTPHeaderField: "If-None-Match")
    if absent == "*", match == nil {
      createOnly = true
    } else if absent == nil, let match {
      _ = try OpenCloudClient.strongETag(match)
      createOnly = false
    } else {
      throw FileUploadError.invalidRequest
    }
    self.destination = destination
    self.length = length
  }

  func validate(_ response: FileUploadResponse, maximumResponseBytes: Int) throws {
    try EndpointPolicy(server: destination).sameOrigin(response.url)
    guard response.url.absoluteString == destination.absoluteString, response.receivedBytes >= 0
    else {
      throw FileUploadError.invalidResponse
    }
    guard response.receivedBytes <= maximumResponseBytes else { throw CloudError.responseTooLarge }
    guard [200, 201, 204].contains(response.status) else { throw CloudError.http(response.status) }
  }
}

private struct UploadSource {
  private struct Fingerprint: Equatable {
    let device: dev_t
    let inode: ino_t
    let length: off_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ info: stat) {
      device = info.st_dev
      inode = info.st_ino
      length = info.st_size
      modifiedSeconds = info.st_mtimespec.tv_sec
      modifiedNanoseconds = info.st_mtimespec.tv_nsec
      changedSeconds = info.st_ctimespec.tv_sec
      changedNanoseconds = info.st_ctimespec.tv_nsec
    }
  }

  let url: URL
  private let fingerprint: Fingerprint

  init(_ source: URL, expectedLength: Int64) throws {
    guard source.isFileURL, source.query == nil, source.fragment == nil,
      source.host == nil || source.host == "" || source.host == "localhost",
      source.user == nil, source.password == nil, !source.path.utf8.contains(0),
      !source.hasDirectoryPath, !source.lastPathComponent.isEmpty
    else { throw FileUploadError.invalidSource }
    // Platform aliases above the private directory are permitted; the leaf must not be a symlink.
    url = source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
      .appendingPathComponent(source.lastPathComponent)
    fingerprint = try Self.read(url)
    guard fingerprint.length == expectedLength else { throw FileUploadError.sizeMismatch }
  }

  func verify() throws {
    guard try Self.read(url) == fingerprint else { throw FileUploadError.sourceChanged }
  }

  private static func read(_ url: URL) throws -> Fingerprint {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else { throw FileUploadError.invalidSource }
    defer { Darwin.close(descriptor) }
    var opened = stat()
    var named = stat()
    guard Darwin.fstat(descriptor, &opened) == 0, Darwin.lstat(url.path, &named) == 0,
      opened.st_mode & S_IFMT == S_IFREG, named.st_mode & S_IFMT == S_IFREG,
      opened.st_size >= 0
    else { throw FileUploadError.invalidSource }
    guard Fingerprint(opened) == Fingerprint(named) else { throw FileUploadError.sourceChanged }
    return Fingerprint(opened)
  }
}

/// The delegate counts and discards response chunks; it never buffers an entire response body.
public struct URLSessionFileUploadTransport: FileUploadTransport {
  #if DEBUG
    private let testProtocolClasses: [AnyClass]
  #endif

  public init() {
    #if DEBUG
      testProtocolClasses = []
    #endif
  }

  #if DEBUG
    // DEV-LIMIT(IOS-006): Native adapter fixtures; absent from Release.
    init(testProtocolClass: AnyClass) {
      testProtocolClasses = [testProtocolClass]
    }
  #endif

  public func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int)
    async throws -> FileUploadResponse
  {
    try await upload(
      request, from: source, maximumResponseBytes: maximumResponseBytes, progress: { _ in })
  }

  public func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse {
    try await upload(
      request, from: source, maximumResponseBytes: maximumResponseBytes,
      start: nil, progress: progress)
  }

  public func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    start: FileUploadStart?, progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse {
    let validated = try UploadRequest(request)
    let original = try UploadSource(source, expectedLength: validated.length)
    guard maximumResponseBytes > 0 else { throw FileUploadError.invalidRequest }
    let (updates, pending) = AsyncStream<FileUploadProgress>.makeStream(
      bufferingPolicy: .bufferingNewest(1))
    let delivery = Task {
      for await update in updates {
        guard !Task.isCancelled else { break }
        await progress(update)
      }
    }
    let delegate = UploadDelegate(
      maximumResponseBytes: maximumResponseBytes, total: validated.length,
      progress: { _ = pending.yield($0) })
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 3_600
    #if DEBUG
      if !testProtocolClasses.isEmpty {
        configuration.protocolClasses = testProtocolClasses
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 5
      }
    #endif
    let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    defer {
      pending.finish()
      delivery.cancel()
      session.invalidateAndCancel()
    }
    let response = try await withTaskCancellationHandler {
      try Task.checkCancellation()
      if let start {
        return try await Self.submit(
          session: session, request: request, source: original.url, delegate: delegate,
          start: start)
      }
      return try await withCheckedThrowingContinuation { continuation in
        delegate.start(
          session.uploadTask(with: request, fromFile: original.url), continuation: continuation)
      }
    } onCancel: {
      delegate.cancel()
      pending.finish()
      delivery.cancel()
    }
    // Progress is best effort. Defer cancels delivery without awaiting an observer,
    // so response validation and completion never depend on presentation work.
    try Task.checkCancellation()
    try original.verify()
    try validated.validate(response, maximumResponseBytes: maximumResponseBytes)
    return response
  }

  @MainActor
  private static func submit(
    session: URLSession, request: URLRequest, source: URL, delegate: UploadDelegate,
    start: FileUploadStart
  ) async throws -> FileUploadResponse {
    try await withCheckedThrowingContinuation { continuation in
      do {
        try Task.checkCancellation()
        try start()
        delegate.start(
          session.uploadTask(with: request, fromFile: source), continuation: continuation)
      } catch {
        continuation.resume(throwing: error)
      }
    }
  }
}

struct UploadResponseCounter {
  let maximum: Int
  private(set) var received = 0

  func acceptDeclaredLength(_ length: Int64) throws {
    guard length <= Int64(maximum) else { throw CloudError.responseTooLarge }
  }

  mutating func consume(_ count: Int) throws {
    guard count >= 0, count <= maximum - received else { throw CloudError.responseTooLarge }
    received += count
  }
}

private final class UploadDelegate: NSObject, URLSessionDataDelegate {
  private struct State {
    var task: URLSessionUploadTask?
    var continuation: CheckedContinuation<FileUploadResponse, any Error>?
    var response: HTTPURLResponse?
    var failure: (any Error)?
    var counter: UploadResponseCounter
    var progress: UploadProgressCounter
  }

  private let state: Mutex<State>
  private let progress: @Sendable (FileUploadProgress) -> Void

  init(
    maximumResponseBytes: Int, total: Int64,
    progress: @escaping @Sendable (FileUploadProgress) -> Void
  ) {
    self.progress = progress
    state = Mutex(
      State(
        counter: UploadResponseCounter(maximum: maximumResponseBytes),
        progress: UploadProgressCounter(total: total)))
  }

  func start(
    _ task: URLSessionUploadTask, continuation: CheckedContinuation<FileUploadResponse, any Error>
  ) {
    let failure = state.withLock { state -> (any Error)? in
      if let failure = state.failure { return failure }
      state.task = task
      state.continuation = continuation
      return nil as (any Error)?
    }
    if let failure { continuation.resume(throwing: failure) } else { task.resume() }
  }

  func cancel() {
    let task = state.withLock { state in
      state.failure = CancellationError()
      return state.task
    }
    task?.cancel()
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
    totalBytesSent: Int64, totalBytesExpectedToSend: Int64
  ) {
    let update = state.withLock { state -> FileUploadProgress? in
      guard state.failure == nil, state.continuation != nil, state.task === task,
        bytesSent >= 0,
        totalBytesExpectedToSend == NSURLSessionTransferSizeUnknown
          || totalBytesExpectedToSend == state.progress.total
      else { return nil }
      return state.progress.consume(totalBytesSent, at: ContinuousClock.now)
    }
    if let update { progress(update) }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    let accepted = state.withLock { state in
      guard state.failure == nil, let http = response as? HTTPURLResponse, http.url != nil else {
        state.failure = state.failure ?? FileUploadError.invalidResponse
        return false
      }
      do {
        try state.counter.acceptDeclaredLength(response.expectedContentLength)
        state.response = http
        return true
      } catch {
        state.failure = error
        return false
      }
    }
    completionHandler(accepted ? .allow : .cancel)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let accepted = state.withLock { state in
      guard state.failure == nil else { return false }
      do {
        try state.counter.consume(data.count)
        return true
      } catch {
        state.failure = error
        return false
      }
    }
    if !accepted { dataTask.cancel() }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    let completion = state.withLock { state in
      let continuation = state.continuation
      state.continuation = nil
      state.task = nil
      let result: Result<FileUploadResponse, any Error>
      if let failure = state.failure ?? error {
        result = .failure(failure)
      } else if let http = state.response, let url = http.url {
        result = .success(
          FileUploadResponse(
            url: url, status: http.statusCode, receivedBytes: state.counter.received))
      } else {
        result = .failure(FileUploadError.invalidResponse)
      }
      return (continuation, result)
    }
    completion.0?.resume(with: completion.1)
  }
}
