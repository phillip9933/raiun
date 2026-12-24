import CryptoKit
import Foundation

/// A device-local receipt key. The protected setup binds it to the vault
/// destination and the source's stable provider identity. It contains no names.
public struct EncryptedCameraUploadID: Sendable {
  public static let maximumStoredBytes = 1_024
  let digest: Data

  public var storageName: String {
    "camera-backup-" + digest.map { String(format: "%02x", $0) }.joined()
  }

  private func binding(accountID: String) -> Data {
    Data("raiun-camera-upload-v1/".utf8) + Data(accountID.utf8) + digest
  }

  public func seal(_ receipt: EncryptedCameraUploadReceipt, accountID: String, key: SymmetricKey)
    throws -> Data
  {
    guard key.bitCount == 256, !accountID.isEmpty, receipt.hasValidRecovery else {
      throw EncryptedCameraCreateError.reviewRequired
    }
    let box = try AES.GCM.seal(
      JSONEncoder().encode(receipt), using: key, authenticating: binding(accountID: accountID))
    guard let bytes = box.combined, bytes.count <= Self.maximumStoredBytes else {
      throw EncryptedCameraCreateError.reviewRequired
    }
    return bytes
  }

  public func open(_ bytes: Data, accountID: String, key: SymmetricKey)
    throws -> EncryptedCameraUploadReceipt
  {
    guard key.bitCount == 256, !accountID.isEmpty, bytes.count <= Self.maximumStoredBytes else {
      throw EncryptedCameraCreateError.reviewRequired
    }
    let data = try AES.GCM.open(
      AES.GCM.SealedBox(combined: bytes), using: key, authenticating: binding(accountID: accountID))
    let receipt = try JSONDecoder().decode(EncryptedCameraUploadReceipt.self, from: data)
    guard receipt.hasValidRecovery else { throw EncryptedCameraCreateError.reviewRequired }
    return receipt
  }
}

public struct EncryptedCameraUploadReceipt: Codable, Equatable, Sendable {
  public let nonce: UUID
  public let verified: Bool
  let recovery: Recovery?

  public init(nonce: UUID, verified: Bool = false) {
    self.nonce = nonce
    self.verified = verified
    recovery = nil
  }

  init(nonce: UUID, recovery: Recovery) {
    self.nonce = nonce
    verified = false
    self.recovery = recovery
  }

  public var canRecover: Bool { !verified && recovery?.isValid == true }

  fileprivate var hasValidRecovery: Bool { recovery == nil || canRecover }

  /// Keep no original name, plaintext hash, key or content in the reservation.
  struct Recovery: Codable, Equatable, Sendable {
    let directoryDigest: Data
    let encodedName: String
    let size: Int64
    let ciphertextDigest: Data

    var isValid: Bool {
      guard directoryDigest.count == 32, ciphertextDigest.count == 32,
        encodedName.utf8.count <= 255, EncryptedSpaceDirectoryClient.isEncodedName(encodedName),
        encodedName.utf8.elementsEqual(encodedName.lowercased().utf8),
        let plaintext = try? RcloneCryptFileFraming.plaintextSize(forCiphertextSize: size)
      else { return false }
      return (1...EncryptedCameraSelection.maximumBytes).contains(plaintext)
    }

    static func fingerprint(_ directory: EncryptedDirectory) -> Data {
      EncryptedOfflineFileIdentity.directoryFingerprint(
        directory, proof: Data("raiun-camera-recovery-v1".utf8))
    }
  }
}

/// The randomized component is encoded with the same live vault owner as the
/// original name. The app keeps the original as the camera review label.
public struct EncryptedCameraUniqueName: Sendable {
  private let name: String
  let nonce: UUID
  public let label: String

  public init(file: EncryptedCameraBackupPlan.File) throws {
    try self.init(file: file, nonce: UUID())
  }

  init(file: EncryptedCameraBackupPlan.File, nonce: UUID) throws {
    guard file.path.count == 1, let original = file.path.first, !original.hasPrefix("."),
      file.media != .other, (1...EncryptedCameraSelection.maximumBytes).contains(file.size)
    else { throw EncryptedCameraCreateError.reviewRequired }
    self.name = try Self.uniqueLabel(original, nonce: nonce)
    self.nonce = nonce
    self.label = original
  }

  static func supports(_ label: String) -> Bool {
    (try? uniqueLabel(label, nonce: UUID())) != nil
  }

  private static func uniqueLabel(_ original: String, nonce: UUID) throws -> String {
    guard !original.hasPrefix(".") else { throw EncryptedCameraCreateError.reviewRequired }
    try EndpointPolicy.validateName(original)
    let ext = (original as NSString).pathExtension
    let base = (original as NSString).deletingPathExtension
    guard !ext.isEmpty, !base.isEmpty else { throw EncryptedCameraCreateError.reviewRequired }
    let candidate = base + "-" + nonce.uuidString.lowercased() + "." + ext
    // The base32-encoded, 16-byte padded rclone name must fit a 255-byte leaf.
    guard candidate.utf8.count <= 143 else { throw EncryptedCameraCreateError.reviewRequired }
    try EndpointPolicy.validateName(candidate)
    return candidate
  }

  func encode(
    for checked: EncryptedCameraSelection, using encode: @Sendable (String) async throws -> String
  ) async throws -> String {
    guard let original = checked.file.path.first, original.utf8.elementsEqual(label.utf8)
    else { throw EncryptedCameraCreateError.reviewRequired }
    return try await encode(name)
  }
}
