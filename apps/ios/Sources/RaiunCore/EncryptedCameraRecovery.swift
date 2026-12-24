import Foundation

/// Only the existing opaque receipt key goes into the pending index. The
/// actual evidence must still authenticate under this account and storage slot.
extension EncryptedCameraUploadID {
  public init?(pendingKey: String) {
    guard pendingKey.utf8.count == 64,
      pendingKey.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return nil }
    var bytes = Data()
    var tail = pendingKey[...]
    while !tail.isEmpty {
      guard let byte = UInt8(tail.prefix(2), radix: 16) else { return nil }
      bytes.append(byte)
      tail = tail.dropFirst(2)
    }
    self.init(digest: bytes)
  }

  public var pendingKey: String {
    digest.map { String(format: "%02x", $0) }.joined()
  }
}

extension EncryptedCameraUploadReceipt {
  public func pendingOriginal(in folder: EncryptedDirectory) -> (encodedName: String, size: Int64)?
  {
    guard canRecover, let recovery,
      recovery.directoryDigest == Recovery.fingerprint(folder)
    else { return nil }
    return (recovery.encodedName, recovery.size)
  }
}

extension EncryptedCameraUploadID {
  /// Separate the prepared package from a sent reservation. A changed vault
  /// proof or a replacement parent cannot discover or authenticate the package.
  public static func preparedImport(in directory: EncryptedDirectory, proof: Data) throws -> Self {
    guard !proof.isEmpty else { throw EncryptedCameraCreateError.reviewRequired }
    return Self(
      digest: EncryptedOfflineFileIdentity.directoryFingerprint(
        directory, proof: Data("raiun-vault-import-package-v1/".utf8) + proof))
  }

  public static func submittedImport(_ nonce: UUID) -> Self {
    VaultMutationName.receiptID(nonce, domain: "raiun-vault-file-import-v1")
  }
}
