#if RAIUN_VAULT_LINKED
  import Darwin
  import Foundation
  import RaiunCore

  /// Hold plaintext only in an unlinked protected file until full authentication.
  /// The Files destination is explicit, external and cannot be recalled by Raiun.
  enum VaultFileExport {
    enum Outcome { case saved, occupied, failed, uncertain }

    static func isPickerFailure(_ error: Error) -> Bool {
      !(error is CancellationError) && (error as? CocoaError)?.code != .userCancelled
    }

    static func save(
      _ download: EncryptedVaultDownload, name: String, to folder: URL,
      directory: URL, proof: Data,
      account: CloudAccount, credential: AccessCredential, owner: VaultCodecOwner,
      scope: VaultCodecScope, requireSession: @escaping @Sendable () async throws -> Void,
      progress: @escaping @Sendable (Int64, Int64) async throws -> Void,
      recheck: @escaping @Sendable () async throws -> Void
    ) async throws {
      try await requireSession()
      let destination = try OCNoteExport.VaultDestination(folder: folder, name: name)
      let manager = FileManager.default
      let transfer = try VaultDownloadLease(
        directory: directory, key: download.checkpointKey(proof: proof))
      defer { transfer.release() }
      let file = transfer.result
      try await download.receive(
        to: file, checkpoint: transfer.checkpoint,
        account: account, credential: credential, progress: progress, requireSession: requireSession
      )
      defer { try? manager.removeItem(at: file) }
      try await requireSession()
      let reader = try await authenticatedReader(
        file, length: download.plaintextBytes, owner: owner, scope: scope)
      defer { try? reader.close() }
      try await recheck()
      try await requireSession()
      try Task.checkCancellation()
      let lease = PhotoBackupRunLease()
      defer { lease.revoke() }
      try await withTaskCancellationHandler {
        try destination.save(reader, length: download.plaintextBytes) {
          try Task.checkCancellation()
          guard lease.isOpen else { throw CancellationError() }
        }
      } onCancel: {
        lease.revoke()
      }
    }

    static func authenticatedReader(
      _ file: URL, length: Int64, owner: VaultCodecOwner,
      scope: VaultCodecScope
    ) async throws -> FileHandle {
      let source = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
      guard source >= 0 else { throw OCNoteExportError.stageUnavailable }
      defer { _ = Darwin.close(source) }
      let temporary = FileManager.default.temporaryDirectory
      try VaultTransferStorage.requireSpace(for: length, in: temporary)
      let (reader, writer) = try VaultPhotoOriginalReader.openUnlinkedFile(in: temporary)
      do {
        let size = try await owner.decryptFile(
          source, expectedLength: length, to: writer.fileDescriptor, scope: scope)
        try writer.close()
        guard size == length else { throw OCNoteExportError.stageUnavailable }
      } catch {
        try? reader.close()
        try? writer.close()
        throw error
      }
      return reader
    }
  }
#endif
