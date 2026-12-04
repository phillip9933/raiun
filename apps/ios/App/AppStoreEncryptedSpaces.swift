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

    func encryptedSpaceChildren(
      _ directory: EncryptedDirectory, context: AccountSearchContext,
      require: @escaping @MainActor @Sendable () throws -> Void
    ) async throws -> [EncryptedDirectoryEntry] {
      try require()
      let access = try await credential(context.account)
      try require()
      let client = EncryptedSpaceDirectoryClient(account: encryptedSpaceAccount(context))
      return try await checkedSearchResult(context: context) {
        try await client.children(of: directory, credential: access) { try await require() }
      }
    }

    private func encryptedSpaceAccount(_ context: AccountSearchContext) -> CloudAccount {
      CloudAccount(
        id: context.account.id, server: context.account.server,
        displayName: context.account.displayName)
    }
  }
#endif
