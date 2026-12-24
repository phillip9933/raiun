#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore

  /// One explicit change in an unlocked vault. The UI can show a path, but
  /// only directory handles from the current session can authorize it.
  struct VaultLocationChange: Sendable {
    enum Kind: Sendable { case newFolder, rename, move, trash }
    enum Outcome: Sendable { case saved, trashed, occupied, failed, uncertain, draftBlocked }
    enum Blocker: Error { case savedDraft }
    enum Proposal: Sendable {
      case folder(EncryptedVaultFolderProposal)
      case move(EncryptedVaultMoveProposal)
      case trash(EncryptedVaultTrash)

      var id: UUID {
        switch self {
        case .folder(let item): item.id
        case .move(let item): item.id
        case .trash(let item): item.id
        }
      }

      var name: String {
        switch self {
        case .folder(let item): item.name
        case .move(let item): item.name
        case .trash(let item): item.name
        }
      }

      var receipt: EncryptedCameraUploadReceipt {
        switch self {
        case .folder(let item): item.receipt
        case .move(let item): item.receipt
        case .trash(let item): item.receipt
        }
      }

      var receiptID: EncryptedCameraUploadID {
        switch self {
        case .folder(let item): item.receiptID
        case .move(let item): item.receiptID
        case .trash(let item): item.receiptID
        }
      }

      func accepts(_ destination: EncryptedDirectory) -> Bool {
        switch self {
        case .folder(let item): item.matchesDestination(destination)
        case .move(let item): item.matchesDestination(destination)
        case .trash(let item): item.matchesParent(destination)
        }
      }
    }

    let id = UUID()
    let kind: Kind
    let sourcePath: String
    let sourceRoute: [EncryptedDirectory]
    let original: String
    let entry: EncryptedDirectoryEntry?
    private(set) var label: String
    private(set) var review: Proposal?
    private(set) var invalidName = false
    private(set) var invalidDestination = false

    init(
      kind: Kind, original: String, entry: EncryptedDirectoryEntry?,
      sourceRoute: [EncryptedDirectory], path: String
    ) {
      self.kind = kind
      self.original = original
      self.entry = entry
      self.sourceRoute = sourceRoute
      self.sourcePath = path
      label = original
    }

    var browsing: Bool { kind == .move && review == nil }

    func permits(_ folder: EncryptedDirectory) -> Bool {
      browsing && entry?.folder?.sameVaultLocation(as: folder) != true
    }

    func canReview(in destination: EncryptedDirectory) -> Bool {
      guard let parent = sourceRoute.last, review == nil else { return false }
      return parent.sameVaultLocation(as: destination) == (kind != .move)
    }

    mutating func edit(_ text: String) {
      guard review == nil else { return }
      label = text
      invalidDestination = false
      invalidName = false
    }

    mutating func prepare(in destination: EncryptedDirectory, epoch: UUID) {
      invalidDestination = false
      guard canReview(in: destination), let parent = sourceRoute.last else { return }
      do {
        switch kind {
        case .newFolder:
          guard entry == nil else { return }
          review = .folder(
            try EncryptedVaultFolderProposal(
              parent: destination, name: label, sessionEpoch: epoch))
        case .trash:
          guard let entry, let root = sourceRoute.first else { return }
          review = .trash(
            try EncryptedVaultTrash(
              entry: entry, label: original, parent: parent, root: root, sessionEpoch: epoch))
        case .rename, .move:
          guard let entry else { return }
          // An extension change can make a saved draft unreachable in the editor.
          if entry.folder == nil
            && (label as NSString).pathExtension.lowercased()
              != (original as NSString).pathExtension.lowercased()
          {
            invalidName = true
            return
          }
          review = .move(
            try EncryptedVaultMoveProposal(
              source: entry, from: parent, to: destination, name: label, sessionEpoch: epoch))
        }
      } catch EncryptedVaultFolderMutationError.invalidName {
        invalidName = true
      } catch {
        invalidDestination = true
      }
    }
  }
  extension VaultLocationChange.Proposal {
    func submit(
      account: CloudAccount, credential: AccessCredential, epoch: UUID,
      owner: VaultCodecOwner, scope: VaultCodecScope,
      requireSession: @escaping @Sendable () async throws -> Void,
      recheckRoot: @escaping @Sendable () async throws -> EncryptedDirectory,
      recheckSource: @escaping @Sendable () async throws -> EncryptedDirectory,
      recheckDestination: @escaping @Sendable () async throws -> EncryptedDirectory,
      reserve: @escaping @Sendable () async throws -> Void
    ) async throws {
      let client = EncryptedVaultFolderClient(account: account)
      let encode: @Sendable (String) async throws -> String = {
        try await owner.encodeName($0, scope: scope)
      }
      let decode: @Sendable (String) async throws -> String = {
        try await owner.decodeName($0, scope: scope)
      }
      switch self {
      case .folder(let item):
        _ = try await client.createFolder(
          item, credential: credential, sessionEpoch: epoch,
          encode: encode, decode: decode, requireSession: requireSession,
          recheckParent: recheckDestination, reserve: reserve)
      case .trash(let item):
        try await client.moveToTrash(
          item, credential: credential, sessionEpoch: epoch, encode: encode, decode: decode,
          requireSession: requireSession, recheckSource: recheckSource, recheckRoot: recheckRoot,
          reserve: reserve)
      case .move(let item):
        _ = try await client.move(
          item, credential: credential, sessionEpoch: epoch,
          encode: encode, decode: decode, requireSession: requireSession,
          recheckSource: recheckSource, recheckDestination: recheckDestination, reserve: reserve)
      }
    }
  }
#endif
