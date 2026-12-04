import Foundation

/// A version-checked ciphertext response and its expected plaintext length from listing metadata.
public struct EncryptedFileCiphertext: Sendable {
  public let bytes: Data
  public let expectedPlaintextBytes: Int
}

/// Reads one complete ciphertext object without a local file or a plaintext output.
/// The caller supplies its current account and vault admission at every stage.
public struct EncryptedFileContentClient: Sendable {
  private let account: CloudAccount
  private let transport: any FileDownloadTransport

  public init(
    account: CloudAccount, transport: any FileDownloadTransport = URLSessionFileDownloadTransport()
  ) {
    self.account = account
    self.transport = transport
  }

  public func read(
    _ file: EncryptedFile, in vault: EncryptedSpaceLocator, sessionEpoch: UUID,
    credential: AccessCredential, requireSession: @Sendable () async throws -> Void
  ) async throws -> EncryptedFileCiphertext {
    try await read(
      file, scope: .space(vault), sessionEpoch: sessionEpoch,
      credential: credential, requireSession: requireSession)
  }

  public func read(
    _ file: EncryptedFile, in directory: EncryptedDirectory, sessionEpoch: UUID,
    credential: AccessCredential, requireSession: @Sendable () async throws -> Void
  ) async throws -> EncryptedFileCiphertext {
    try await read(
      file, scope: directory.scope, sessionEpoch: sessionEpoch,
      credential: credential, requireSession: requireSession)
  }

  private func read(
    _ file: EncryptedFile, scope: EncryptedReadScope, sessionEpoch: UUID,
    credential: AccessCredential, requireSession: @Sendable () async throws -> Void
  ) async throws -> EncryptedFileCiphertext {
    try Task.checkCancellation()
    try file.scope.requireAccount(account)
    guard file.sessionEpoch == sessionEpoch, file.scope.hasSameIdentity(as: scope) else {
      throw EncryptedSpaceProofError.staleLocator
    }
    try scope.requireResource(
      file.url, policy: EndpointPolicy(server: account.server), allowRoot: false)
    try await requireSession()
    try Task.checkCancellation()
    var request = URLRequest(url: file.url)
    request.httpMethod = "GET"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue(file.strongETag, forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let response = CiphertextResponse(file: file)
    do {
      try await transport.receive(
        request,
        validate: { metadata in
          try await requireSession()
          try await response.accept(metadata)
        },
        consume: { chunk in
          try await requireSession()
          try await response.append(chunk)
        })
    } catch {
      if error is CancellationError || (error as? URLError)?.code == .cancelled {
        throw CancellationError()
      }
      if let failure = error as? FileDownloadError { throw failure }
      if let failure = error as? CloudError { throw failure }
      throw CloudError.network
    }
    let ciphertext = try await response.finish()
    try await requireSession()
    try Task.checkCancellation()
    return ciphertext
  }
}

private actor CiphertextResponse {
  private enum Phase { case awaitingResponse, accepted, closed }
  private let file: EncryptedFile
  private var phase = Phase.awaitingResponse
  private var bytes = Data()

  init(file: EncryptedFile) { self.file = file }

  func accept(_ metadata: FileDownloadMetadata) throws {
    do {
      guard phase == .awaitingResponse,
        metadata.url.absoluteString.utf8.elementsEqual(file.url.absoluteString.utf8)
      else { throw FileDownloadError.invalidResponse }
      try FileDownloader.validate(
        metadata, source: file.url, expectedETag: file.strongETag,
        expectedLength: Int64(file.ciphertextBytes))
      bytes.reserveCapacity(file.ciphertextBytes)
      phase = .accepted
    } catch {
      close()
      throw error
    }
  }

  func append(_ chunk: Data) throws {
    try Task.checkCancellation()
    guard phase == .accepted else {
      close()
      throw FileDownloadError.invalidResponse
    }
    guard chunk.count <= file.ciphertextBytes - bytes.count else {
      close()
      throw FileDownloadError.sizeMismatch
    }
    bytes.append(chunk)
  }

  func finish() throws -> EncryptedFileCiphertext {
    defer { close() }
    try Task.checkCancellation()
    guard phase == .accepted else { throw FileDownloadError.invalidResponse }
    guard bytes.count == file.ciphertextBytes else { throw FileDownloadError.sizeMismatch }
    let header = Data(bytes.prefix(RcloneCryptFileFraming.headerSize))
    guard (try? RcloneCryptFileFraming.parseHeader(header)) != nil else {
      throw FileDownloadError.invalidResponse
    }
    return EncryptedFileCiphertext(
      bytes: bytes, expectedPlaintextBytes: file.expectedPlaintextBytes)
  }

  private func close() {
    phase = .closed
    bytes = Data()
  }
}
