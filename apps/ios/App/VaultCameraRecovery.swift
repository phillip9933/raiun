#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore

  struct VaultCameraRecovery: Identifiable, Sendable {
    struct Listing: Sendable {
      var items: [VaultCameraRecovery] = []
      var incomplete = false
    }

    let key: EncryptedCameraUploadID
    let receipt: EncryptedCameraUploadReceipt
    let encodedName: String
    let size: Int64
    var id: UUID { receipt.nonce }

    @MainActor func verify(
      storage: OfflineVaultFileStore, directory: EncryptedDirectory,
      account: CloudAccount, credential: AccessCredential,
      requireSession: @escaping @Sendable () async throws -> Void
    ) async throws {
      try await requireSession()
      guard try storage.cameraUpload(key) == receipt,
        let pending = receipt.pendingOriginal(in: directory),
        pending.encodedName == encodedName, pending.size == size
      else { throw EncryptedCameraCreateError.reviewRequired }
      let client = EncryptedCameraCreateClient(account: account)
      try await client.recoverUnique(
        receipt, in: directory, credential: credential,
        requireSession: requireSession)
      try await requireSession()
      try storage.confirmIndexedCameraUpload(receipt, id: key)
    }
  }
#endif
