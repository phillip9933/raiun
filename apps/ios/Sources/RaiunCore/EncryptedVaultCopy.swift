import CryptoKit
import Foundation

/// One explicitly reviewed copy of the listed version, within its unlocked vault.
public struct EncryptedVaultCopy: Sendable {
  public let label: String
  public let name: String
  public let operationID: UUID
  let nonce: UUID
  public let receiptID: EncryptedCameraUploadID
  let original: EncryptedVaultDownload
  let source: EncryptedDirectory
  let destination: EncryptedDirectory

  public init(
    original: EncryptedVaultDownload, label: String, from source: EncryptedDirectory,
    to destination: EncryptedDirectory, account: CloudAccount, sessionEpoch: UUID,
    operationID: UUID
  ) throws {
    try self.init(
      original: original, label: label, from: source, to: destination, account: account,
      sessionEpoch: sessionEpoch, operationID: operationID, nonce: UUID())
  }

  init(
    original: EncryptedVaultDownload, label: String, from source: EncryptedDirectory,
    to destination: EncryptedDirectory, account: CloudAccount, sessionEpoch: UUID,
    operationID: UUID, nonce: UUID
  ) throws {
    try source.scope.requireAccount(account)
    try destination.scope.requireAccount(account)
    guard original.epoch == sessionEpoch, original.parent.sameVaultLocation(as: source),
      source.scope.hasSameIdentity(as: destination.scope)
    else { throw EncryptedCameraCreateError.reviewRequired }
    try EndpointPolicy.validateName(label)
    let stem = (label as NSString).deletingPathExtension
    let ext = (label as NSString).pathExtension
    let unique = "-" + nonce.uuidString.lowercased()
    // The encrypted base32 leaf can safely encode at most 143 plaintext bytes.
    let keepExtension = !ext.isEmpty && ext.utf8.count + unique.utf8.count + 2 <= 143
    let suffix = keepExtension ? unique + "." + ext : unique
    var basename = keepExtension ? stem : label
    while !basename.isEmpty && basename.utf8.count + suffix.utf8.count > 143 {
      basename.removeLast()
    }
    if basename.isEmpty { basename = String("copy".prefix(143 - suffix.utf8.count)) }
    name = basename + suffix
    try EndpointPolicy.validateName(name)
    self.label = label
    self.original = original
    self.source = source
    self.destination = destination
    self.operationID = operationID
    self.nonce = nonce
    let binding = Data("raiun-vault-file-copy-v1/\(operationID.uuidString)".utf8)
    receiptID = EncryptedCameraUploadID(digest: Data(SHA256.hash(data: binding)))
  }

  public func matchesSource(_ directory: EncryptedDirectory) -> Bool {
    source.sameVaultLocation(as: directory)
  }

  public func matchesDestination(_ directory: EncryptedDirectory) -> Bool {
    destination.sameVaultLocation(as: directory)
  }

}

/// Creates a single encrypted copy after authenticating the entire file.
/// The caller owns live vault admission and a durable pre-submission receipt.
public struct EncryptedVaultCopyClient: Sendable {
  private let writer: EncryptedCameraCreateClient
  private let sourceListing: EncryptedSpaceDirectoryClient

  public init(account: CloudAccount) {
    writer = EncryptedCameraCreateClient(account: account)
    sourceListing = EncryptedSpaceDirectoryClient(account: account)
  }

  init(writer: EncryptedCameraCreateClient, sourceListing: EncryptedSpaceDirectoryClient) {
    self.writer = writer
    self.sourceListing = sourceListing
  }

  @discardableResult public func copy(
    _ proposal: EncryptedVaultCopy, in directory: EncryptedDirectory, ciphertext: URL,
    credential: AccessCredential,
    authenticate: @Sendable (URL, Int64) async throws -> Void,
    encode: @Sendable (String) async throws -> String,
    requireSession: @escaping @Sendable () async throws -> Void,
    recheckOriginal: @escaping @Sendable () async throws -> EncryptedDirectory,
    reserve: @Sendable (EncryptedCameraUploadReceipt) async throws -> Void
  ) async throws -> EncryptedCameraUploadReceipt {
    guard proposal.matchesDestination(directory) else {
      throw EncryptedCameraCreateError.reviewRequired
    }
    try await requireSession()
    let encoded = try await encode(proposal.name)
    guard proposal.original.url.lastPathComponent.lowercased() != encoded.lowercased() else {
      throw EncryptedCameraCreateError.occupied
    }
    let stage = try await EncryptedVaultCiphertextStage(
      file: ciphertext, plaintextSize: proposal.original.plaintextBytes)
    guard stage.size == proposal.original.ciphertextBytes
    else {
      throw EncryptedCameraCreateError.invalidStage
    }
    // Bind the stage digest before authentication. The writer rechecks the
    // complete digest afterwards, before reserving the one upload attempt.
    try await requireSession()
    try await authenticate(ciphertext, proposal.original.plaintextBytes)
    try await requireSession()
    let receipt = EncryptedCameraUploadReceipt(
      nonce: proposal.nonce,
      recovery: .init(
        directoryDigest: EncryptedCameraUploadReceipt.Recovery.fingerprint(directory),
        encodedName: encoded, size: stage.size, ciphertextDigest: stage.digest))
    guard receipt.canRecover else { throw EncryptedCameraCreateError.invalidStage }
    try await writer.sendVaultCreate(
      reviewedDirectory: proposal.destination, in: directory, encodedName: encoded, stage: stage,
      credential: credential, requireSession: requireSession,
      requireSubmission: {
        let source = try await recheckOriginal()
        guard proposal.matchesSource(source) else {
          throw EncryptedCameraCreateError.reviewRequired
        }
        let children = try await sourceListing.children(
          of: source, credential: credential, sessionEpoch: proposal.original.epoch,
          requireCompleteResponse: true, requireSession: requireSession)
        guard children.contains(where: proposal.original.matches)
        else { throw EncryptedCameraCreateError.reviewRequired }
      }, checkOriginal: { _ in }, reserve: { try await reserve(receipt) })
    return receipt
  }
}
