#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore

  enum VaultCameraCiphertext {
    @MainActor static func withStage(
      for checked: EncryptedCameraSelection, original: FileHandle, owner: VaultCodecOwner,
      scope: VaultCodecScope, requireCurrent: @MainActor () throws -> Void,
      deliver: @MainActor (EncryptedCameraCiphertextStage) async throws -> Void
    ) async throws {
      try requireCurrent()
      try await withTemporaryFile { file in
        let stage = try await encrypt(
          checked, original: original, to: file, owner: owner,
          scope: scope, requireCurrent: requireCurrent)
        try await deliver(stage)
      }
    }

    /// Release both original descriptors before starting a network request.
    @MainActor static func withPhotoStage(
      item: EncryptedPhotoPage.Item, owner: VaultCodecOwner, scope: VaultCodecScope,
      requireCurrent: @MainActor () throws -> Void,
      deliver: @MainActor (EncryptedCameraSelection, EncryptedCameraCiphertextStage) async throws ->
        Void
    ) async throws {
      try requireCurrent()
      try await withTemporaryFile { file in
        let lease = PhotoBackupRunLease()
        defer { lease.revoke() }
        let (checked, stage) = try await withTaskCancellationHandler {
          try await VaultPhotoOriginalReader.withOriginal(
            item.original, maximumBytes: EncryptedCameraSelection.maximumBytes,
            current: { lease.isOpen }
          ) { original, length in
            let checked = try item.admit(byteCount: length)
            let stage = try await encrypt(
              checked, original: original, to: file, owner: owner,
              scope: scope, requireCurrent: requireCurrent)
            return (checked, stage)
          }
        } onCancel: {
          lease.revoke()
        }
        try requireCurrent()
        try await deliver(checked, stage)
      }
    }

    @MainActor private static func withTemporaryFile(
      _ operation: @MainActor (URL) async throws -> Void
    ) async throws {
      let manager = FileManager.default
      let directory = manager.temporaryDirectory.appendingPathComponent(
        "vault-camera-" + UUID().uuidString, isDirectory: true)
      try manager.createDirectory(
        at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
      defer { try? manager.removeItem(at: directory) }
      try await operation(directory.appendingPathComponent("encrypted", isDirectory: false))
    }

    @MainActor private static func encrypt(
      _ checked: EncryptedCameraSelection, original: FileHandle, to file: URL,
      owner: VaultCodecOwner, scope: VaultCodecScope, requireCurrent: @MainActor () throws -> Void
    ) async throws -> EncryptedCameraCiphertextStage {
      try requireCurrent()
      let expected = try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: checked.file.size)
      try VaultTransferStorage.requireSpace(for: expected, in: file.deletingLastPathComponent())
      let length = try await owner.encryptFile(
        original.fileDescriptor, expectedLength: checked.file.size, to: file, scope: scope)
      try requireCurrent()
      guard length == expected else { throw EncryptedCameraCreateError.invalidStage }
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
      return try await EncryptedCameraCiphertextStage(file: file, selection: checked)
    }
  }
#endif
