import Foundation

/// An explicit Files import bound to the folder and unique name the user reviewed.
public struct EncryptedVaultImport: Sendable {
  public let id: UUID
  public let name: String
  public let receiptID: EncryptedCameraUploadID
  private let directory: EncryptedDirectory

  public init(label: String, directory: EncryptedDirectory, account: CloudAccount) throws {
    try directory.scope.requireAccount(account)
    let id = UUID()
    self.id = id
    self.name = try VaultMutationName.unique(label, nonce: id, preserveExtension: true)
    self.receiptID = .submittedImport(id)
    self.directory = directory
  }

  public func matchesDestination(_ directory: EncryptedDirectory) -> Bool {
    self.directory.sameVaultLocation(as: directory)
  }

  /// Prepare evidence for the private, already encrypted stage without making a network request.
  public func prepare(
    ciphertext: URL, plaintextBytes: Int64, encode: @Sendable (String) async throws -> String
  ) async throws -> EncryptedCameraUploadReceipt {
    try Task.checkCancellation()
    let stage = try await EncryptedVaultCiphertextStage(
      file: ciphertext, plaintextSize: plaintextBytes)
    let encodedName = try await encode(name)
    let evidence = EncryptedCameraUploadReceipt.Recovery(
      directoryDigest: EncryptedCameraUploadReceipt.Recovery.fingerprint(directory),
      encodedName: encodedName, size: stage.size, ciphertextDigest: stage.digest)
    let receipt = EncryptedCameraUploadReceipt(nonce: id, recovery: evidence)
    guard receipt.canRecover else { throw EncryptedCameraCreateError.reviewRequired }
    try stage.verifyMetadata()
    try Task.checkCancellation()
    return receipt
  }

  /// The caller admits the protected import receipt and reserves it exclusively before dispatch.
  /// A failed write must be reconciled by readback under that receipt.
  public static func submit(
    _ receipt: EncryptedCameraUploadReceipt, in directory: EncryptedDirectory,
    account: CloudAccount, credential: AccessCredential, ciphertext: URL,
    requireSession: @escaping @Sendable () async throws -> Void,
    reserve: @Sendable () async throws -> Void
  ) async throws {
    try await submit(
      receipt, in: directory, account: account, credential: credential, ciphertext: ciphertext,
      requireSession: requireSession, reserve: reserve,
      writer: EncryptedCameraCreateClient(account: account))
  }

  static func submit(
    _ receipt: EncryptedCameraUploadReceipt, in directory: EncryptedDirectory,
    account: CloudAccount, credential: AccessCredential, ciphertext: URL,
    requireSession: @escaping @Sendable () async throws -> Void,
    reserve: @Sendable () async throws -> Void, writer: EncryptedCameraCreateClient
  ) async throws {
    try Task.checkCancellation()
    try await requireSession()
    try directory.scope.requireAccount(account)
    guard let pending = receipt.pendingOriginal(in: directory), let evidence = receipt.recovery
    else { throw EncryptedCameraCreateError.reviewRequired }
    let plaintextBytes = try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: pending.size)
    let stage = try await EncryptedVaultCiphertextStage(
      file: ciphertext, plaintextSize: plaintextBytes)
    guard stage.size == pending.size, stage.digest == evidence.ciphertextDigest else {
      throw EncryptedCameraCreateError.invalidStage
    }
    try await writer.sendVaultCreate(
      reviewedDirectory: directory, in: directory, encodedName: pending.encodedName,
      stage: stage, credential: credential, requireSession: requireSession, requireSubmission: {},
      checkOriginal: { _ in }, reserve: reserve)
  }
}
