import Foundation

/// A reviewed move to a visible folder under the same unlocked root. Recovery
/// uses ordinary vault moves, including from another compatible client.
public struct EncryptedVaultTrash: Sendable {
  // A cross-device folder name. It must not change with the display language.
  public static let folderName = "Raiun Trash"
  public let id: UUID
  public let name: String
  public let receipt: EncryptedCameraUploadReceipt
  public let receiptID: EncryptedCameraUploadID
  let root: EncryptedDirectory
  let parent: EncryptedDirectory
  let entry: EncryptedDirectoryEntry
  let label: String
  let epoch: UUID
  let attempt = VaultMutationAttempt()

  public init(
    entry: EncryptedDirectoryEntry, label: String, parent: EncryptedDirectory,
    root: EncryptedDirectory, sessionEpoch: UUID
  ) throws {
    guard root.lineage.count == 1, parent.scope.hasSameIdentity(as: root.scope),
      parent.lineage.first == root.lineage.first, entry.sessionEpoch == sessionEpoch,
      entry.listedParent.sameVaultLocation(as: parent), entry.strongETag != nil,
      !parent.lineage.contains(entry.id),
      !root.sameVaultLocation(as: parent)
        || FolderSyncReview.foldedName(label) != FolderSyncReview.foldedName(Self.folderName)
    else { throw EncryptedVaultFolderMutationError.reviewRequired }
    let nonce = UUID()
    self.id = nonce
    self.root = root
    self.parent = parent
    self.entry = entry
    self.label = label
    self.epoch = sessionEpoch
    name = try VaultMutationName.unique(
      label, nonce: nonce, preserveExtension: entry.folder == nil, replaceExistingSuffix: true)
    receipt = EncryptedCameraUploadReceipt(nonce: nonce)
    receiptID = VaultMutationName.receiptID(nonce, domain: "raiun-vault-trash-v1")
  }

  public func matchesParent(_ directory: EncryptedDirectory) -> Bool {
    parent.sameVaultLocation(as: directory)
  }
}

extension EncryptedVaultFolderClient {
  public func moveToTrash(
    _ proposal: EncryptedVaultTrash, credential: AccessCredential, sessionEpoch: UUID,
    encode: @Sendable (String) async throws -> String,
    decode: @Sendable (String) async throws -> String,
    requireSession: @Sendable () async throws -> Void,
    recheckSource: @Sendable () async throws -> EncryptedDirectory,
    recheckRoot: @Sendable () async throws -> EncryptedDirectory,
    reserve: @Sendable () async throws -> Void
  ) async throws {
    guard sessionEpoch == proposal.epoch else {
      throw EncryptedVaultFolderMutationError.reviewRequired
    }
    try await proposal.attempt.consume()
    let root = proposal.root
    let folder = EncryptedVaultTrash.folderName
    let target = try await mutationTarget(
      folder, in: root, encode: encode, decode: decode, requireSession: requireSession)
    let source = proposal.entry
    let label = try await decode(source.encodedName)
    guard label.utf8.elementsEqual(proposal.label.utf8),
      try await encode(label).utf8.elementsEqual(source.encodedName.lowercased().utf8)
    else { throw EncryptedVaultFolderMutationError.reviewRequired }

    @Sendable func existingFolder() async throws -> EncryptedDirectory? {
      let entries = try await checkedChildren(
        of: root, credential: credential, sessionEpoch: sessionEpoch,
        requireSession: requireSession, recheck: recheckRoot)
      if entries.contains(where: { $0.encodedName == target.encoded }) {
        let entry = try await createdEntry(
          at: target, name: folder, in: entries, decode: decode, requireSession: requireSession)
        guard let directory = entry.folder, !proposal.parent.lineage.contains(entry.id),
          source.id != entry.id
        else { throw EncryptedVaultFolderMutationError.reviewRequired }
        return directory
      }
      try await requireAvailable(
        target, name: folder, in: entries, decode: decode, requireSession: requireSession)
      return nil
    }

    let destination: EncryptedDirectory
    let reserved: Bool
    if let existing = try await existingFolder() {
      destination = existing
      reserved = false
    } else {
      // Confirm the reviewed source before creating even an empty directory.
      let before = try await checkedChildren(
        of: proposal.parent, credential: credential, sessionEpoch: sessionEpoch,
        requireSession: requireSession, recheck: recheckSource)
      guard
        before.contains(where: {
          $0.id == source.id && $0.encodedName == source.encodedName
            && $0.strongETag == source.strongETag && $0.ciphertextBytes == source.ciphertextBytes
            && ($0.folder != nil) == (source.folder != nil)
        })
      else { throw EncryptedVaultFolderMutationError.reviewRequired }
      let created = try await createFolder(
        EncryptedVaultFolderProposal(trashIn: root, sessionEpoch: sessionEpoch),
        credential: credential, sessionEpoch: sessionEpoch, encode: encode, decode: decode,
        requireSession: requireSession, recheckParent: recheckRoot, reserve: reserve)
      guard let folder = created.folder else {
        throw EncryptedVaultFolderMutationError.reviewRequired
      }
      destination = folder
      reserved = true
    }
    let request = try EncryptedVaultMoveProposal(
      source: source, from: proposal.parent, to: destination, name: label,
      sessionEpoch: sessionEpoch, nonce: proposal.id)
    guard request.name.utf8.elementsEqual(proposal.name.utf8) else {
      throw EncryptedVaultFolderMutationError.reviewRequired
    }
    _ = try await move(
      request, credential: credential, sessionEpoch: sessionEpoch, encode: encode, decode: decode,
      requireSession: requireSession, recheckSource: recheckSource,
      recheckDestination: {
        guard let fresh = try await existingFolder() else {
          throw EncryptedVaultFolderMutationError.reviewRequired
        }
        return fresh
      }, reserve: { if !reserved { try await reserve() } })
  }
}
