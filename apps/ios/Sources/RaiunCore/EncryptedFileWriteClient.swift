import CryptoKit
import Foundation

public enum EncryptedFileWriteError: Error, Equatable, Sendable {
  case invalidCiphertext
  case staleFile
  case rejected(Int)
  /// The PUT may have reached the server. Keep the draft and inspect the current version.
  case outcomeUncertain
}

/// Replaces only the exact listed encrypted object. The caller owns fresh root,
/// account, scene and vault-session admission. No request is retried.
public struct EncryptedFileWriteClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport
  private let downloader: any FileDownloadTransport

  public init(
    account: CloudAccount, transport: any HTTPTransport = URLSessionTransport(),
    downloader: any FileDownloadTransport = URLSessionFileDownloadTransport()
  ) {
    self.account = account
    self.transport = transport
    self.downloader = downloader
  }

  public func replace(
    _ file: EncryptedFile, in directory: EncryptedDirectory, sessionEpoch: UUID,
    expectedOriginalDigest: Data, ciphertext: Data, credential: AccessCredential,
    format: EncryptedVaultDraftEnvelope.Format = .offline,
    requireSession: @escaping @Sendable () async throws -> Void
  ) async throws {
    guard expectedOriginalDigest.count == 32,
      (1...format.maximumPlaintextBytes).contains(file.expectedPlaintextBytes)
    else { throw EncryptedFileWriteError.staleFile }
    guard
      (1...Int64(format.maximumPlaintextBytes)).contains(
        (try? RcloneCryptFileFraming.plaintextSize(forCiphertextSize: Int64(ciphertext.count))) ?? 0
      ),
      (try? RcloneCryptFileFraming.parseHeader(
        Data(ciphertext.prefix(RcloneCryptFileFraming.headerSize)))) != nil
    else { throw EncryptedFileWriteError.invalidCiphertext }
    try file.scope.requireAccount(account)
    guard file.sessionEpoch == sessionEpoch, file.scope.hasSameIdentity(as: directory.scope)
    else { throw EncryptedFileWriteError.staleFile }

    let listing = EncryptedSpaceDirectoryClient(account: account, transport: transport)
    let before = try await listing.children(
      of: directory, credential: credential, sessionEpoch: sessionEpoch,
      requireCompleteResponse: true, requireSession: requireSession)
    guard
      let current = before.compactMap({ $0.replacementFile(format: format) }).first(where: {
        $0.id == file.id && $0.url.absoluteString.utf8.elementsEqual(file.url.absoluteString.utf8)
      }), current.strongETag.utf8.elementsEqual(file.strongETag.utf8),
      current.ciphertextBytes == file.ciphertextBytes
    else { throw EncryptedFileWriteError.staleFile }

    let reader = EncryptedFileContentClient(account: account, transport: downloader)
    let original = try await reader.read(
      current, in: directory, sessionEpoch: sessionEpoch, credential: credential,
      requireSession: requireSession)
    guard Data(SHA256.hash(data: original.bytes)) == expectedOriginalDigest else {
      throw EncryptedFileWriteError.staleFile
    }
    try Task.checkCancellation()
    try await requireSession()
    try Task.checkCancellation()
    let destination: URL
    if format == .onlineText {
      destination = try resourceIDDestination(current)
      try await verifyAlias(
        destination, for: current, credential: credential, requireSession: requireSession)
    } else {
      destination = current.url
    }
    var request = URLRequest(url: destination)
    request.httpMethod = "PUT"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue(
      try OpenCloudClient.strongETag(current.strongETag), forHTTPHeaderField: "If-Match")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    request.setValue(String(ciphertext.count), forHTTPHeaderField: "Content-Length")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")

    // From this point a transport failure or cancellation cannot establish that
    // the server did not write. Never retry the PUT or discard the draft here.
    do {
      let response: HTTPResponse
      if format == .onlineText {
        response = try await sendOnlineText(
          request, ciphertext: ciphertext, requireSession: requireSession)
      } else {
        request.httpBody = ciphertext
        response = try await transport.send(request, maximumResponseBytes: 64 * 1_024)
      }
      try Task.checkCancellation()
      try await requireSession()
      guard let url = response.url,
        url.absoluteString.utf8.elementsEqual(destination.absoluteString.utf8),
        response.contentRange == nil, response.body.isEmpty,
        response.contentEncoding == nil || response.contentEncoding?.lowercased() == "identity"
      else { throw EncryptedFileWriteError.outcomeUncertain }
      if [400, 401, 403, 404, 409, 412, 423].contains(response.status) {
        throw EncryptedFileWriteError.rejected(response.status)
      }
      guard [200, 204].contains(response.status) else {
        throw EncryptedFileWriteError.outcomeUncertain
      }
      let after = try await listing.children(
        of: directory, credential: credential, sessionEpoch: sessionEpoch,
        requireCompleteResponse: true, requireSession: requireSession)
      guard
        let updated = after.compactMap({ $0.replacementFile(format: format) }).first(where: {
          $0.id == current.id
            && $0.url.absoluteString.utf8.elementsEqual(current.url.absoluteString.utf8)
        }), updated.ciphertextBytes == ciphertext.count,
        !updated.strongETag.utf8.elementsEqual(current.strongETag.utf8)
      else { throw EncryptedFileWriteError.outcomeUncertain }
      if let tag = response.etag {
        guard try OpenCloudClient.strongETag(tag).utf8.elementsEqual(updated.strongETag.utf8)
        else { throw EncryptedFileWriteError.outcomeUncertain }
      }
      let readback = try await reader.read(
        updated, in: directory, sessionEpoch: sessionEpoch, credential: credential,
        requireSession: requireSession)
      guard readback.bytes == ciphertext else { throw EncryptedFileWriteError.outcomeUncertain }
      try Task.checkCancellation()
      try await requireSession()
      try Task.checkCancellation()
    } catch CloudError.http(let status)
      where format == .onlineText
      && [400, 401, 403, 404, 409, 412, 423].contains(status)
    {
      throw EncryptedFileWriteError.rejected(status)
    } catch let error as EncryptedFileWriteError {
      throw error
    } catch {
      throw EncryptedFileWriteError.outcomeUncertain
    }
  }

  private func resourceIDDestination(_ file: EncryptedFile) throws -> URL {
    let root: URL
    switch file.scope {
    case .space(let locator): root = locator.advertisedRoot
    case .folder(let locator): root = locator.space.davRoot
    }
    let policy = try EndpointPolicy(server: account.server)
    try policy.davRoot(root)
    guard let id = String(data: file.id, encoding: .utf8),
      let storage = root.cloudPathSegments.last,
      id.utf8.starts(with: (storage + "!").utf8)
    else { throw EncryptedFileWriteError.staleFile }
    let parts = storage.split(separator: "$", omittingEmptySubsequences: false)
    let node = id.dropFirst(storage.count + 1)
    guard parts.count == 2, parts.allSatisfy(Self.validID), Self.validID(node),
      !node.utf8.elementsEqual(parts[1].utf8)
    else { throw EncryptedFileWriteError.staleFile }
    let alias = account.server.appendingPathComponent("dav/spaces", isDirectory: true)
      .appendingPathComponent(id, isDirectory: true)
    try policy.davRoot(alias)
    return alias
  }

  private static func validID(_ id: Substring) -> Bool {
    !id.isEmpty && id.utf8.count <= 128
      && id.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
          || $0 == 45 || $0 == 95
      }
  }

  private func verifyAlias(
    _ url: URL, for file: EncryptedFile, credential: AccessCredential,
    requireSession: @escaping @Sendable () async throws -> Void
  ) async throws {
    var request = URLRequest(url: url)
    request.httpMethod = "HEAD"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue(file.strongETag, forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let admission = VersionHeadAdmission(
      url: url, etag: file.strongETag, length: Int64(file.ciphertextBytes))
    try await requireSession()
    try await downloader.receive(
      request, validate: { try await admission.accept($0) },
      consume: { _ in try await admission.rejectBody() })
    try await admission.finish()
    try await requireSession()
  }

  private func sendOnlineText(
    _ request: URLRequest, ciphertext: Data,
    requireSession: @escaping @Sendable () async throws -> Void
  ) async throws -> HTTPResponse {
    let client = OpenCloudClient(account: account, transport: transport)
    let stage = try FolderSyncStage(expectedSize: Int64(ciphertext.count))
    defer { try? stage.discard() }
    let chunkSize = 65_536
    for index in stride(from: 0, to: ciphertext.count, by: chunkSize) {
      try await requireSession()
      try stage.append(ciphertext.subdata(in: index..<min(index + chunkSize, ciphertext.count)))
    }
    try stage.seal()
    return try await client.sendSyncStage(
      request, stage: stage, expected: [200, 204], requireCurrent: requireSession)
  }

}
