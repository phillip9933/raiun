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
    requireSession: @escaping @Sendable () async throws -> Void
  ) async throws {
    guard expectedOriginalDigest.count == 32 else { throw EncryptedFileWriteError.staleFile }
    guard
      (1...Int64(EncryptedOfflineFileEnvelope.maximumPlaintextBytes)).contains(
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
      let current = before.compactMap(\.file).first(where: {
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
    var request = URLRequest(url: current.url)
    request.httpMethod = "PUT"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue(
      try OpenCloudClient.strongETag(current.strongETag), forHTTPHeaderField: "If-Match")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    request.setValue(String(ciphertext.count), forHTTPHeaderField: "Content-Length")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.httpBody = ciphertext

    // From this point a transport failure or cancellation cannot establish that
    // the server did not write. Never retry the PUT or discard the draft here.
    do {
      let response = try await transport.send(request, maximumResponseBytes: 64 * 1_024)
      try Task.checkCancellation()
      try await requireSession()
      guard let url = response.url,
        url.absoluteString.utf8.elementsEqual(current.url.absoluteString.utf8),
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
        let updated = after.compactMap(\.file).first(where: {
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
    } catch let error as EncryptedFileWriteError {
      throw error
    } catch {
      throw EncryptedFileWriteError.outcomeUncertain
    }
  }
}
