import CryptoKit
import Foundation

/// An explicit name proposal for one saved draft and the original online item.
public struct EncryptedVaultDraftSibling: Sendable {
  public let name: String
  public let draftRevision: UUID
  public let receipt: EncryptedCameraUploadReceipt
  public let receiptID: EncryptedCameraUploadID
  let original: EncryptedFile
  let directory: EncryptedDirectory

  public init(
    original: EncryptedFile, label: String, in directory: EncryptedDirectory,
    account: CloudAccount, draftRevision: UUID, sessionEpoch: UUID
  ) throws {
    try self.init(
      original: original, label: label, in: directory, account: account,
      draftRevision: draftRevision, sessionEpoch: sessionEpoch, nonce: UUID())
  }

  init(
    original: EncryptedFile, label: String, in directory: EncryptedDirectory,
    account: CloudAccount, draftRevision: UUID, sessionEpoch: UUID, nonce: UUID
  ) throws {
    try directory.scope.requireAccount(account)
    guard original.sessionEpoch == sessionEpoch,
      original.scope.hasSameIdentity(as: directory.scope),
      EncryptedRootMetadata.sameCollection(original.url.deletingLastPathComponent(), directory.url)
    else { throw EncryptedCameraCreateError.reviewRequired }
    try EndpointPolicy.validateName(label)
    let ext = (label as NSString).pathExtension
    let suffix = "-" + nonce.uuidString.lowercased() + "." + ext
    guard ["txt", "md", "markdown"].contains(ext.lowercased()) else {
      throw EncryptedCameraCreateError.reviewRequired
    }
    var stem = (label as NSString).deletingPathExtension
    while !stem.isEmpty && stem.utf8.count + suffix.utf8.count > 143 { stem.removeLast() }
    guard !stem.isEmpty else { throw EncryptedCameraCreateError.reviewRequired }
    let name = stem + suffix
    try EndpointPolicy.validateName(name)
    self.name = name
    self.original = original
    self.directory = directory
    self.draftRevision = draftRevision
    receipt = EncryptedCameraUploadReceipt(nonce: nonce)
    // A draft revision gets one reservation within its sign-in, regardless
    // of the random label proposed by a reopened editor.
    let binding = Data("raiun-vault-draft-sibling-v1/\(draftRevision.uuidString)".utf8)
    receiptID = EncryptedCameraUploadID(digest: Data(SHA256.hash(data: binding)))
  }

  public func matchesDestination(_ directory: EncryptedDirectory) -> Bool {
    self.directory.sameVaultLocation(as: directory)
  }
}

/// Uses the same conditional DAV create and exact ciphertext readback as camera backup.
public struct EncryptedVaultDraftCreateClient: Sendable {
  let writer: EncryptedCameraCreateClient

  public init(account: CloudAccount) {
    writer = EncryptedCameraCreateClient(account: account)
  }

  init(writer: EncryptedCameraCreateClient) { self.writer = writer }

  public func create(
    _ approval: EncryptedVaultDraftSibling, in directory: EncryptedDirectory,
    ciphertext: EncryptedFileCiphertext, file: URL, credential: AccessCredential,
    encode: @Sendable (String) async throws -> String,
    requireSession: @escaping @Sendable () async throws -> Void,
    requireDraft: @escaping @Sendable () async throws -> Void,
    reserve: @Sendable () async throws -> Void
  ) async throws {
    guard
      (1...EncryptedOfflineFileEnvelope.maximumPlaintextBytes).contains(
        ciphertext.expectedPlaintextBytes)
    else { throw EncryptedCameraCreateError.invalidStage }
    try await requireSession()
    let encoded = try await encode(approval.name)
    let originalName = approval.original.url.lastPathComponent
    guard !approval.original.hasEncodedName(encoded) else {
      throw EncryptedCameraCreateError.occupied
    }
    let stage = try await EncryptedVaultCiphertextStage(
      file: file, plaintextSize: Int64(ciphertext.expectedPlaintextBytes))
    guard stage.digest == Data(SHA256.hash(data: ciphertext.bytes)) else {
      throw EncryptedCameraCreateError.invalidStage
    }
    try await writer.sendVaultCreate(
      reviewedDirectory: approval.directory, in: directory, encodedName: encoded, stage: stage,
      credential: credential, requireSession: requireSession, requireSubmission: requireDraft,
      checkOriginal: { children in
        guard
          children.contains(where: {
            $0.id == approval.original.id && $0.folder == nil
              && $0.encodedName.utf8.elementsEqual(originalName.utf8)
          })
        else { throw EncryptedCameraCreateError.reviewRequired }
      }, reserve: reserve)
  }
}
