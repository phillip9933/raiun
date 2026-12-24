#if RAIUN_VAULT_LINKED
  #if os(iOS)
    import os
  #endif
  import Foundation
  import RaiunCore

  struct VaultTextEditorSession {
    enum Status: Equatable {
      case draftSaved, baseChanged, reviewRequired, applied, appliedDraftRetained
    }

    let id = UUID()
    let name: String
    enum Source {
      case listed(EncryptedFile, EncryptedDirectory)
      case snapshot(EncryptedFolderSnapshot.Entry)
    }

    let location: Source
    let identity: EncryptedDraftTarget
    var isSnapshot: Bool {
      if case .snapshot = location { return true }
      return false
    }
    let originalDigest: Data
    let rowID: UUID
    private(set) var source: VaultTextSourcePages
    var bytes: Data { source.bytes }
    let format: EncryptedVaultDraftEnvelope.Format
    var isOnlineText: Bool { format == .onlineText }
    var saved: EncryptedVaultDraftEnvelope.Draft?
    var status: Status?
    var saveAsResult: VaultTextSaveAsResult?
    private(set) var localSaveFailed = false
    var busy = false

    init?(
      rowID: UUID, name: String, file: EncryptedFile, directory: EncryptedDirectory,
      identity: EncryptedOfflineFileIdentity, originalDigest: Data, bytes: Data,
      saved: EncryptedVaultDraftEnvelope.Draft?
    ) {
      self.init(
        rowID: rowID, name: name, location: .listed(file, directory),
        identity: identity.draftTarget,
        originalDigest: originalDigest, bytes: bytes, saved: saved)
    }

    init?(
      rowID: UUID, name: String, location: Source, identity: EncryptedDraftTarget,
      originalDigest: Data, bytes: Data, saved: EncryptedVaultDraftEnvelope.Draft?,
      format: EncryptedVaultDraftEnvelope.Format = .offline
    ) {
      self.name = name
      self.format = format
      self.location = location
      self.identity = identity
      self.originalDigest = originalDigest
      if format == .onlineText, case .snapshot = location { return nil }
      guard
        let source = VaultTextSourcePages(
          bytes: bytes, limit: format.maximumPlaintextBytes, boundedPages: format == .onlineText)
      else { return nil }
      self.source = source
      self.rowID = rowID
      self.saved = saved
      if let saved { status = saved.matches(identity) ? .draftSaved : .baseChanged }
    }

    var hasEdits: Bool { source.hasEdits }

    var canEdit: Bool {
      !busy && status != .applied && status != .appliedDraftRetained
    }

    var canSave: Bool {
      canEdit && hasEdits && !source.isEmpty
    }

    func canClose(discarding revision: UUID?) -> Bool {
      !busy && (hasEdits ? revision == source.revision : revision == nil)
    }

    func canSave(closing revision: UUID?) -> Bool {
      canSave && (revision == nil || revision == source.revision)
    }

    var canApply: Bool {
      !isSnapshot && canEdit && !hasEdits && saved?.matches(identity) == true
        && status != .reviewRequired
    }

    var canSaveAs: Bool {
      !isSnapshot && !isOnlineText && canEdit && !hasEdits && saved != nil
        && saveAsResult?.needsFolderRefresh != true
    }

    mutating func move(to page: Int, from token: UUID) -> Bool {
      !busy && source.move(to: page, from: token)
    }

    mutating func replaceText(_ text: String, on token: UUID) -> Bool {
      guard canEdit, source.replace(text, on: token) else { return false }
      localSaveFailed = false
      if status == .draftSaved { status = nil }
      return true
    }

    // A failed local save or discard must never clear an uncertain or
    // already completed server action. Keep that admission state separate.
    mutating func didFailLocalChange() {
      busy = false
      localSaveFailed = true
      if status == .draftSaved { status = nil }
    }

    mutating func didSave(_ draft: EncryptedVaultDraftEnvelope.Draft) {
      localSaveFailed = false
      if saved?.id != draft.id { saveAsResult = nil }
      saved = draft
      source.markSaved()
      if status != .reviewRequired {
        status = draft.matches(identity) ? .draftSaved : .baseChanged
      }
    }
  }

  enum VaultOnlineTextMemory {
    static func requireCapacity() throws {
      #if os(iOS)
        let limit = UInt64(EncryptedVaultDraftEnvelope.Format.onlineText.maximumPlaintextBytes)
        guard UInt64(os_proc_available_memory()) >= limit * 8 else {
          throw VaultCodecError.unavailable
        }
      #endif
    }
  }

  /// Uses the verified bridge writer. Only ciphertext is put in the staging directory.
  enum VaultTextCiphertextStage {
    static func seal(
      _ bytes: Data, using owner: VaultCodecOwner, scope: VaultCodecScope,
      format: EncryptedVaultDraftEnvelope.Format = .offline
    ) async throws -> EncryptedFileCiphertext {
      let manager = FileManager.default
      let stage = manager.temporaryDirectory.appendingPathComponent(
        "vault-text-" + UUID().uuidString, isDirectory: true)
      try manager.createDirectory(
        at: stage, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
      defer { try? manager.removeItem(at: stage) }
      let url = stage.appendingPathComponent("encrypted", isDirectory: false)
      var input = bytes
      let length =
        if format == .onlineText {
          try await owner.encryptOnlineText(&input, to: url, scope: scope)
        } else {
          try await owner.encryptContent(&input, to: url, scope: scope)
        }
      try Task.checkCancellation()
      let file = try FileHandle(forReadingFrom: url)
      defer { try? file.close() }
      let limit = try Int(
        RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: Int64(format.maximumPlaintextBytes))
      )
      guard (1...Int64(limit)).contains(length),
        let ciphertext = try file.read(upToCount: limit + 1), ciphertext.count == length,
        try file.read(upToCount: 1)?.isEmpty != false
      else { throw EncryptedVaultDraftEnvelope.Error.invalidDraft }
      return try EncryptedVaultDraftEnvelope.ciphertext(
        ciphertext, expectedPlaintextBytes: bytes.count, format: format)
    }
  }
#endif
