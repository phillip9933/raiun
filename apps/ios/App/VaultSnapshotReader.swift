#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore

  /// A read capability carries no server locator, destination or credential.
  struct VaultSnapshotReader: Sendable {
    let owner: VaultCodecOwner
    let scope: VaultCodecScope
    private let permission: EncryptedFolderSnapshot.OfflineApproval?

    init(owner: VaultCodecOwner, scope: VaultCodecScope) {
      self.owner = owner
      self.scope = scope
      permission = nil
    }

    init(
      approval: EncryptedFolderSnapshot.OfflineApproval, account: CloudAccount, epoch: UUID
    ) throws {
      try approval.requireAccount(account)
      // No root URL. This scope cannot produce a biometric binding.
      let scope = VaultCodecScope(
        accountID: account.id, server: account.server, spaceID: approval.scope.cacheName,
        rootID: approval.generation.uuidString, epoch: epoch)
      self.owner = VaultCodecOwner(scope: scope)
      self.scope = scope
      permission = approval
    }

    @MainActor
    func open(
      password: VaultPasswordBuffer,
      requireAccess: @MainActor () throws -> Void,
      requireCurrent: @MainActor () throws -> Void,
      load: @MainActor () throws -> EncryptedFolderSnapshot
    ) async throws -> (EncryptedFolderSnapshot, VaultSnapshotListing) {
      defer { password.wipe() }
      guard let approval = permission else { throw CancellationError() }
      try requireCurrent()
      try await owner.unlock(password: password.take(), proof: approval.opaqueProof, scope: scope)
      try requireCurrent()
      let snapshot = try load()
      try approval.requireSnapshot(snapshot)
      let listing = try await VaultSnapshotListing(
        snapshot: snapshot, requireAccess: requireAccess,
        decode: { try await owner.decodeName($0, scope: scope) })
      try requireCurrent()
      return (snapshot, listing)
    }
  }
#endif
