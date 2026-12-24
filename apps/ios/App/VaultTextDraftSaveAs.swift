#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore

  struct VaultTextSaveAsReview: Sendable {
    let editorID: UUID
    let sourceRevision: UUID
    let target: EncryptedVaultDraftSibling
  }

  enum VaultTextSaveAsResult {
    case saved, reviewRequired, failed

    var needsFolderRefresh: Bool {
      switch self {
      case .saved, .reviewRequired: true
      case .failed: false
      }
    }
  }

  enum VaultTextDraftSaveAs {
    @MainActor static func withStagedCiphertext(
      _ ciphertext: EncryptedFileCiphertext, deliver: @MainActor (URL) async throws -> Void
    ) async throws {
      try Task.checkCancellation()
      let manager = FileManager.default
      let stage = manager.temporaryDirectory.appendingPathComponent(
        "vault-copy-" + UUID().uuidString, isDirectory: true)
      try manager.createDirectory(
        at: stage, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
      defer { try? manager.removeItem(at: stage) }
      let file = stage.appendingPathComponent("encrypted", isDirectory: false)
      // Large encrypted copies share this stage with small drafts. Wait for the
      // write to finish before cancellation can remove the protected directory.
      let writer = Task.detached(priority: .userInitiated) {
        try Task.checkCancellation()
        try ciphertext.bytes.write(
          to: file, options: [.withoutOverwriting, .completeFileProtection])
      }
      try await withTaskCancellationHandler {
        try await writer.value
      } onCancel: {
        writer.cancel()
      }
      try Task.checkCancellation()
      try await deliver(file)
    }
  }
#endif
