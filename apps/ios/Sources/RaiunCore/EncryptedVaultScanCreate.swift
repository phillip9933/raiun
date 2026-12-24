import CryptoKit
import Foundation

/// One selected scan format and a user-reviewed name bound to the unlocked folder.
public struct EncryptedVaultScanProposal: Sendable {
  public static let maximumPlaintextBytes = 32 * 1_024 * 1_024
  public let label: String
  public let name: String
  public let captureID: UUID
  public let receipt: EncryptedCameraUploadReceipt
  public let receiptID: EncryptedCameraUploadID
  let directory: EncryptedDirectory

  public init(
    label: String, captureID: UUID, directory: EncryptedDirectory, account: CloudAccount
  ) throws {
    try self.init(
      label: label, captureID: captureID, directory: directory, account: account, nonce: UUID())
  }

  init(
    label: String, captureID: UUID, directory: EncryptedDirectory, account: CloudAccount,
    nonce: UUID
  ) throws {
    try directory.scope.requireAccount(account)
    try EndpointPolicy.validateName(label)
    let ext = (label as NSString).pathExtension
    let suffix = "-" + nonce.uuidString.lowercased() + "." + ext
    guard ["pdf", "jpg"].contains(ext.lowercased()) else {
      throw EncryptedCameraCreateError.reviewRequired
    }
    var stem = (label as NSString).deletingPathExtension
    while !stem.isEmpty && stem.utf8.count + suffix.utf8.count > 143 { stem.removeLast() }
    guard !stem.isEmpty else { throw EncryptedCameraCreateError.reviewRequired }
    name = stem + suffix
    try EndpointPolicy.validateName(name)
    self.label = label
    self.captureID = captureID
    self.directory = directory
    receipt = EncryptedCameraUploadReceipt(nonce: nonce)
    let binding = Data("raiun-vault-scan-create-v1/\(captureID.uuidString)".utf8)
    receiptID = EncryptedCameraUploadID(digest: Data(SHA256.hash(data: binding)))
  }

  public func matchesDestination(_ directory: EncryptedDirectory) -> Bool {
    self.directory.sameVaultLocation(as: directory)
  }
}

/// An explicitly authorized randomized create. It does not grant an atomic server capability.
public struct EncryptedVaultScanCreateClient: Sendable {
  private let writer: EncryptedCameraCreateClient

  public init(account: CloudAccount) { writer = EncryptedCameraCreateClient(account: account) }

  init(writer: EncryptedCameraCreateClient) { self.writer = writer }

  public func create(
    _ proposal: EncryptedVaultScanProposal, in directory: EncryptedDirectory,
    ciphertext: URL, plaintextBytes: Int, credential: AccessCredential,
    encode: @Sendable (String) async throws -> String,
    requireSession: @escaping @Sendable () async throws -> Void,
    reserve: @Sendable () async throws -> Void
  ) async throws {
    guard (1...EncryptedVaultScanProposal.maximumPlaintextBytes).contains(plaintextBytes),
      proposal.matchesDestination(directory)
    else { throw EncryptedCameraCreateError.reviewRequired }
    try await requireSession()
    let encoded = try await encode(proposal.name)
    let stage = try await EncryptedVaultCiphertextStage(
      file: ciphertext, plaintextSize: Int64(plaintextBytes))
    try await writer.sendVaultCreate(
      reviewedDirectory: proposal.directory, in: directory, encodedName: encoded, stage: stage,
      credential: credential, requireSession: requireSession, requireSubmission: {},
      checkOriginal: { _ in }, reserve: reserve)
  }
}
