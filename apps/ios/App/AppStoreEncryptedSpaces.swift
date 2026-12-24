#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore

  extension AppStore {
    func encryptedSpaces(
      context: AccountSearchContext, require: @MainActor () throws -> Void
    ) async throws -> [EncryptedSpaceLocator] {
      try require()
      let access = try await credential(context.account)
      try require()
      let client = makeClient(context.account)
      return try await checkedSearchResult(context: context) {
        try await client.listEncryptedSpaces(credential: access)
      }
    }

    func encryptedSpaceProof(
      _ locator: EncryptedSpaceLocator, context: AccountSearchContext,
      require: @MainActor () throws -> Void
    ) async throws -> EncryptedSpaceRootProof {
      try require()
      let access = try await credential(context.account)
      try require()
      let client = EncryptedSpaceRootProofClient(account: encryptedSpaceAccount(context))
      return try await checkedSearchResult(context: context) {
        try await client.fetch(for: locator, credential: access)
      }
    }

    func encryptedFolders(
      _ parent: EncryptedSpaceBrowser.FolderParent, context: AccountSearchContext,
      require: @MainActor () throws -> Void
    ) async throws -> [EncryptedFolderLocator] {
      try require()
      let access = try await credential(context.account)
      try require()
      let client = makeClient(context.account)
      return try await checkedSearchResult(context: context) {
        try await client.encryptedFolders(
          at: parent.url, parentID: parent.id, in: parent.space, credential: access)
      }
    }

    func encryptedFolderProof(
      _ locator: EncryptedFolderLocator, context: AccountSearchContext,
      require: @MainActor () throws -> Void
    ) async throws -> EncryptedFolderRootProof {
      try require()
      let access = try await credential(context.account)
      try require()
      let client = EncryptedFolderRootProofClient(account: encryptedSpaceAccount(context))
      return try await checkedSearchResult(context: context) {
        try await client.fetch(for: locator, credential: access)
      }
    }

    func encryptedSpaceChildren(
      _ directory: EncryptedDirectory, context: AccountSearchContext, sessionEpoch: UUID,
      requireCompleteResponse: Bool = false,
      require: @escaping @MainActor @Sendable () throws -> Void
    ) async throws -> [EncryptedDirectoryEntry] {
      try require()
      let access = try await credential(context.account)
      try require()
      let client = EncryptedSpaceDirectoryClient(account: encryptedSpaceAccount(context))
      return try await checkedSearchResult(context: context) {
        try await client.children(
          of: directory, credential: access, sessionEpoch: sessionEpoch,
          requireCompleteResponse: requireCompleteResponse
        ) { try await require() }
      }
    }

    func encryptedFileCiphertext(
      _ file: EncryptedFile, in vault: EncryptedDirectory,
      context: AccountSearchContext, sessionEpoch: UUID,
      require: @escaping @MainActor @Sendable () throws -> Void
    ) async throws -> EncryptedFileCiphertext {
      try require()
      let access = try await credential(context.account)
      try require()
      let client = EncryptedFileContentClient(account: encryptedSpaceAccount(context))
      return try await checkedSearchResult(context: context) {
        try await client.read(
          file, in: vault, sessionEpoch: sessionEpoch, credential: access
        ) { try await require() }
      }
    }

    func replaceEncryptedText(
      _ file: EncryptedFile, in directory: EncryptedDirectory,
      context: AccountSearchContext, sessionEpoch: UUID, originalDigest: Data, ciphertext: Data,
      format: EncryptedVaultDraftEnvelope.Format = .offline,
      require: @escaping @MainActor @Sendable () throws -> Void
    ) async throws {
      guard !isUITest else { throw CancellationError() }
      try require()
      let access = try await credential(context.account)
      try require()
      let client = EncryptedFileWriteClient(account: encryptedSpaceAccount(context))
      try await checkedSearchResult(context: context) {
        try await client.replace(
          file, in: directory, sessionEpoch: sessionEpoch, expectedOriginalDigest: originalDigest,
          ciphertext: ciphertext, credential: access, format: format,
          requireSession: { try await require() })
      }
    }

    private func encryptedSpaceAccount(_ context: AccountSearchContext) -> CloudAccount {
      CloudAccount(
        id: context.account.id, server: context.account.server,
        displayName: context.account.displayName)
    }
  }
#endif
