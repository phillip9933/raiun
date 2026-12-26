import CryptoKit
import Foundation

/// A single reviewed item bound to the original activated vault folder.
public struct EncryptedCameraSelection: Sendable {
  /// The largest size representable in the linked codec and file offsets.
  public static let maximumBytes = RcloneCryptFileFraming.maximumFilePlaintextSize
  public let file: EncryptedCameraBackupPlan.File
  let plan: EncryptedCameraBackupPlan.Selection

  public func matchesDestination(_ directory: EncryptedDirectory) -> Bool {
    plan.destination.sameVaultLocation(as: directory)
  }
}

public enum EncryptedCameraCreateError: Error, Equatable, Sendable {
  case unsupportedDestination, occupied, invalidStage, reviewRequired
}

/// Created only after checking the exact reviewed parent and its commit contract.
struct EncryptedVaultCreateTarget: Sendable {
  let url: URL

  init(
    reviewedDirectory: EncryptedDirectory, directory: EncryptedDirectory,
    encodedName: String, account: CloudAccount
  ) throws {
    guard reviewedDirectory.sameVaultLocation(as: directory),
      EncryptedSpaceDirectoryClient.isEncodedName(encodedName),
      encodedName.utf8.elementsEqual(encodedName.lowercased().utf8), encodedName.utf8.count <= 255
    else { throw EncryptedCameraCreateError.reviewRequired }
    try directory.scope.requireAccount(account)
    url = directory.url.appendingPathComponent(encodedName, isDirectory: false)
    try directory.scope.requireResource(
      url, policy: EndpointPolicy(server: account.server), allowRoot: false)
  }

  func validate(_ request: URLRequest) throws {
    guard let destination = request.url,
      destination.absoluteString.utf8.elementsEqual(url.absoluteString.utf8),
      request.value(forHTTPHeaderField: "If-None-Match") == "*",
      request.value(forHTTPHeaderField: "If-Match") == nil,
      request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream"
    else { throw FileUploadError.invalidRequest }
  }
}

/// Explicit foreground vault creation. Exact-name operations require verified
/// atomic creation in the reviewed parent. Advertisements grant no capability.
public struct EncryptedCameraCreateClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport
  private let download: any FileDownloadTransport
  private let upload: (any FileUploadTransport)?
  private let supportsCreate: @Sendable (EncryptedDirectory) -> Bool

  public init(account: CloudAccount) {
    self.init(
      account: account, transport: URLSessionTransport(),
      download: URLSessionFileDownloadTransport(), supportsCreate: { _ in false })
  }

  init(
    account: CloudAccount, transport: any HTTPTransport, download: any FileDownloadTransport,
    upload: (any FileUploadTransport)? = nil,
    supportsCreate: @escaping @Sendable (EncryptedDirectory) -> Bool
  ) {
    self.account = account
    self.transport = transport
    self.download = download
    self.upload = upload
    self.supportsCreate = supportsCreate
  }

  public func canCreate(in directory: EncryptedDirectory) -> Bool {
    guard directory.lineage.count > 1, (try? directory.scope.requireAccount(account)) != nil
    else { return false }
    return supportsCreate(directory)
  }

  public func create(
    _ review: EncryptedCameraSelection, in directory: EncryptedDirectory, encodedName: String,
    stage: EncryptedCameraCiphertextStage, credential: AccessCredential,
    requireSession: @escaping @Sendable () async throws -> Void,
    requireOriginal: @escaping @Sendable () async throws -> Void,
    start: FileUploadStart? = nil
  ) async throws {
    guard canCreate(in: directory) else { throw EncryptedCameraCreateError.unsupportedDestination }
    try await send(
      review, in: directory, encodedName: encodedName, stage: stage, credential: credential,
      requireSession: requireSession, requireOriginal: requireOriginal, requireCreateContract: true,
      start: start)
  }

  /// Opt-in fallback. A fresh encrypted random leaf avoids normal collisions.
  /// If-None-Match is still sent, but only a verified server contract can
  /// exclude the remaining check-to-commit race.
  /// Reserve synchronously at transport submission, after upload preflight.
  /// A cancelled preflight leaves the original eligible for another pass.
  @discardableResult public func createUnique(
    _ review: EncryptedCameraSelection, name: EncryptedCameraUniqueName,
    in directory: EncryptedDirectory, stage: EncryptedCameraCiphertextStage,
    credential: AccessCredential,
    encode: @Sendable (String) async throws -> String,
    requireSession: @escaping @Sendable () async throws -> Void,
    requireOriginal: @escaping @Sendable () async throws -> Void,
    reserve: @escaping @MainActor @Sendable (EncryptedCameraUploadReceipt) throws -> Void
  ) async throws -> EncryptedCameraUploadReceipt {
    try await requireSession()
    let encoded = try await name.encode(for: review, using: encode)
    let evidence = EncryptedCameraUploadReceipt.Recovery(
      directoryDigest: EncryptedCameraUploadReceipt.Recovery.fingerprint(directory),
      encodedName: encoded, size: stage.ciphertext.size, ciphertextDigest: stage.ciphertext.digest)
    let receipt = EncryptedCameraUploadReceipt(nonce: name.nonce, recovery: evidence)
    guard receipt.canRecover else { throw EncryptedCameraCreateError.invalidStage }
    try await send(
      review, in: directory, encodedName: encoded, stage: stage, credential: credential,
      requireSession: requireSession, requireOriginal: requireOriginal,
      requireCreateContract: false,
      start: { try reserve(receipt) })
    return receipt
  }

  /// Resolve an uncertain create by reading the exact ciphertext once. A
  /// missing, changed or unverified result must keep its reservation.
  public func recoverUnique(
    _ receipt: EncryptedCameraUploadReceipt, in directory: EncryptedDirectory,
    credential: AccessCredential, requireSession: @escaping @Sendable () async throws -> Void
  ) async throws {
    try Task.checkCancellation()
    try await requireSession()
    guard receipt.canRecover, let evidence = receipt.recovery,
      evidence.directoryDigest == EncryptedCameraUploadReceipt.Recovery.fingerprint(directory)
    else { throw EncryptedCameraCreateError.reviewRequired }
    let target = try EncryptedVaultCreateTarget(
      reviewedDirectory: directory, directory: directory,
      encodedName: evidence.encodedName, account: account)
    let listing = EncryptedSpaceDirectoryClient(account: account, transport: transport)
    let before = try await listing.children(
      of: directory, credential: credential, requireCompleteResponse: true,
      requireSession: requireSession)
    guard let entry = matchingFile(before, encodedName: evidence.encodedName, size: evidence.size),
      let etag = entry.strongETag
    else { throw EncryptedCameraCreateError.reviewRequired }
    try await verifyRemote(
      target.url, etag: etag, size: evidence.size, digest: evidence.ciphertextDigest,
      credential: credential, requireSession: requireSession)
    let after = try await listing.children(
      of: directory, credential: credential, requireCompleteResponse: true,
      requireSession: requireSession)
    guard let current = matchingFile(after, encodedName: evidence.encodedName, size: evidence.size),
      current.id == entry.id, current.strongETag.map({ $0.utf8.elementsEqual(etag.utf8) }) == true
    else { throw EncryptedCameraCreateError.reviewRequired }
    try await requireSession()
    try Task.checkCancellation()
  }

  private func send(
    _ review: EncryptedCameraSelection, in directory: EncryptedDirectory, encodedName: String,
    stage: EncryptedCameraCiphertextStage, credential: AccessCredential,
    requireSession: @escaping @Sendable () async throws -> Void,
    requireOriginal: @escaping @Sendable () async throws -> Void, requireCreateContract: Bool,
    start: FileUploadStart?
  ) async throws {
    guard review.matchesDestination(directory), stage.isBound(to: review) else {
      throw EncryptedCameraCreateError.invalidStage
    }
    try await sendVaultCreate(
      reviewedDirectory: review.plan.destination, in: directory, encodedName: encodedName,
      stage: stage.ciphertext, credential: credential, requireSession: requireSession,
      requireSubmission: {
        try await requireOriginal()
        guard !requireCreateContract || canCreate(in: directory) else {
          throw EncryptedCameraCreateError.unsupportedDestination
        }
      },
      checkOriginal: { _ in }, reserve: {}, start: start)
  }

  func sendVaultCreate(
    reviewedDirectory: EncryptedDirectory, in directory: EncryptedDirectory, encodedName: String,
    stage: EncryptedVaultCiphertextStage, credential: AccessCredential,
    requireSession: @escaping @Sendable () async throws -> Void,
    requireSubmission: @escaping @Sendable () async throws -> Void,
    checkOriginal: @Sendable ([EncryptedDirectoryEntry]) throws -> Void,
    reserve: @Sendable () async throws -> Void, start: FileUploadStart? = nil
  ) async throws {
    let target = try EncryptedVaultCreateTarget(
      reviewedDirectory: reviewedDirectory, directory: directory,
      encodedName: encodedName, account: account)
    let listing = EncryptedSpaceDirectoryClient(account: account, transport: transport)
    let before = try await listing.children(
      of: directory, credential: credential, requireCompleteResponse: true,
      requireSession: requireSession)
    guard !before.contains(where: { $0.encodedName.lowercased() == encodedName }) else {
      throw EncryptedCameraCreateError.occupied
    }
    try checkOriginal(before)
    try await stage.verifyDigest(requireCurrent: requireSession)
    let requireUpload: @Sendable () async throws -> Void = {
      try Task.checkCancellation()
      try await requireSession()
      try await requireSubmission()
      try await requireSession()
      try stage.verifyMetadata()
      try Task.checkCancellation()
    }
    try await requireUpload()
    var request = URLRequest(url: target.url)
    request.httpMethod = "PUT"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("*", forHTTPHeaderField: "If-None-Match")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    request.setValue(String(stage.size), forHTTPHeaderField: "Content-Length")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    _ = try UploadRequest(request, encryptedCreate: target)
    try await reserve()
    try await requireSession()
    try Task.checkCancellation()
    do {
      let limit = 64 * 1_024
      let response: FileUploadResponse
      if let upload {
        response = try await upload.upload(
          request, from: stage.url, maximumResponseBytes: limit, start: start, progress: { _ in })
      } else {
        response = try await URLSessionFileUploadTransport(syncAdmission: requireUpload)
          .uploadEncryptedVaultCreate(
            request, from: stage.url, target: target, maximumResponseBytes: limit, start: start)
      }
      try await requireSession()
      guard response.status == 201, response.receivedBytes == 0, response.contentRange == nil,
        response.url.absoluteString.utf8.elementsEqual(target.url.absoluteString.utf8)
      else { throw EncryptedCameraCreateError.reviewRequired }
      let after = try await listing.children(
        of: directory, credential: credential, requireCompleteResponse: true,
        requireSession: requireSession)
      guard let entry = matchingFile(after, encodedName: encodedName, size: stage.size),
        let etag = entry.strongETag,
        response.etag.map({ $0.utf8.elementsEqual(etag.utf8) }) != false
      else { throw EncryptedCameraCreateError.reviewRequired }
      try await verifyRemote(
        target.url, etag: etag, size: stage.size, digest: stage.digest,
        credential: credential, requireSession: requireSession)
      try await requireSession()
      try Task.checkCancellation()
    } catch {
      // No retry after a possible submission. Compare again against the current server.
      throw EncryptedCameraCreateError.reviewRequired
    }
  }

  private func matchingFile(
    _ entries: [EncryptedDirectoryEntry], encodedName: String, size: Int64
  ) -> EncryptedDirectoryEntry? {
    entries.first {
      $0.encodedName.utf8.elementsEqual(encodedName.utf8)
        && $0.folder == nil && $0.ciphertextBytes == size
    }
  }

  private func verifyRemote(
    _ url: URL, etag: String, size: Int64, digest: Data, credential: AccessCredential,
    requireSession: @escaping @Sendable () async throws -> Void
  ) async throws {
    try await requireSession()
    try Task.checkCancellation()
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue(etag, forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let verification = EncryptedCameraReadback(size: size)
    try await download.receive(request) { metadata in
      try await requireSession()
      guard metadata.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) else {
        throw EncryptedCameraCreateError.reviewRequired
      }
      try FileDownloader.validate(
        metadata, source: url, expectedETag: etag, expectedLength: size)
      try await verification.accept()
    } consume: { chunk in
      try await requireSession()
      try await verification.append(chunk)
    }
    guard try await verification.finalize() == digest else {
      throw EncryptedCameraCreateError.reviewRequired
    }
  }
}

private actor EncryptedCameraReadback {
  let size: Int64
  var accepted = false
  var received: Int64 = 0
  var digest = SHA256()

  init(size: Int64) { self.size = size }

  func accept() throws {
    guard !accepted else { throw EncryptedCameraCreateError.reviewRequired }
    accepted = true
  }

  func append(_ chunk: Data) throws {
    try Task.checkCancellation()
    guard accepted, chunk.count <= size - received else {
      throw EncryptedCameraCreateError.reviewRequired
    }
    received += Int64(chunk.count)
    digest.update(data: chunk)
  }

  func finalize() throws -> Data {
    guard accepted, received == size else { throw EncryptedCameraCreateError.reviewRequired }
    return Data(digest.finalize())
  }
}
