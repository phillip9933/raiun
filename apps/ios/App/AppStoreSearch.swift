import Foundation
import RaiunCore

struct AccountSearchContext: Identifiable, Sendable {
  let id = UUID()
  let account: SavedAccount
  let generation: UUID
}

enum AccountSearchError: LocalizedError {
  case unavailable, sampleAccount

  var errorDescription: String? {
    switch self {
    case .unavailable: "This account changed. Close Search and open it again."
    case .sampleAccount: "These are sample files. Account-wide search needs a connected server."
    }
  }
}

extension AppStore {
  func searchContext() -> AccountSearchContext? {
    guard contentIsReady, !loading, !recoveryRequired, !recoveryInProgress,
      let account = selectedAccount, accounts.contains(account)
    else { return nil }
    return AccountSearchContext(account: account, generation: contextGeneration)
  }

  func searchContextIsCurrent(_ context: AccountSearchContext) -> Bool {
    contentIsReady && !recoveryRequired && !recoveryInProgress
      && contextGeneration == context.generation
      && selectedAccount == context.account && accounts.contains(context.account)
  }

  func search(_ pattern: String, context: AccountSearchContext) async throws -> SearchPage {
    try requireSearchContext(context)
    #if DEBUG
      // DEV-LIMIT(IOS-009): Paired flags use real parsers with in-memory responses only.
      if isUITest && SearchUITestFixture.enabled {
        let page = try await checkedSearchResult(context: context) {
          try await SearchUITestFixture.search(pattern, account: context.account)
        }
        guard page.accountID == context.account.id else { throw CloudError.invalidResponse }
        return page
      }
    #endif
    guard !isUITest else {
      // DEV-LIMIT(IOS-001): Sample accounts must never acquire credentials or send requests.
      throw AccountSearchError.sampleAccount
    }
    let admission = try appLock.captureAdmission()
    let transport = browsingTransport(context.account, admission: admission) {
      try self.requireSearchContext(context)
    }.forSearch()
    let client = SearchClient(account: searchAccount(context), transport: transport)
    let authorization = try await credential(context.account)
    try requireSearchContext(context)
    let page = try await checkedSearchResult(context: context) {
      try await client.search(pattern: pattern, credential: authorization)
    }
    guard page.accountID == context.account.id else { throw CloudError.invalidResponse }
    return page
  }

  func showSearchResult(_ locator: SearchLocator, context: AccountSearchContext) async throws {
    try requireSearchContext(context)
    #if DEBUG
      // DEV-LIMIT(IOS-009): Paired flags use real parsers with in-memory responses only.
      if isUITest && SearchUITestFixture.enabled {
        let location = try await checkedSearchResult(context: context) {
          try await SearchUITestFixture.resolve(locator, account: context.account)
        }
        try installSearchLocation(location, context: context)
        return
      }
    #endif
    guard !isUITest, locator.accountID == context.account.id else {
      throw AccountSearchError.unavailable
    }
    let admission = try appLock.captureAdmission()
    let transport = browsingTransport(context.account, admission: admission) {
      try self.requireSearchContext(context)
    }
    let hydrator = SearchHydrator(account: searchAccount(context), transport: transport)
    let authorization = try await credential(context.account)
    try requireSearchContext(context)
    let location = try await checkedSearchResult(context: context) {
      try await hydrator.resolve(locator, credential: authorization)
    }
    try installSearchLocation(location, context: context)
  }

  /// Network cancellation is cooperative; recheck admission before publishing a late result.
  func checkedSearchResult<Value: Sendable>(
    context: AccountSearchContext, operation: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    try requireSearchContext(context)
    let result = try await network(operation)
    try requireSearchContext(context)
    return result
  }

  private func requireSearchContext(_ context: AccountSearchContext) throws {
    try Task.checkCancellation()
    guard searchContextIsCurrent(context) else { throw AccountSearchError.unavailable }
  }

  private func searchAccount(_ context: AccountSearchContext) -> CloudAccount {
    CloudAccount(
      id: context.account.id, server: context.account.server,
      displayName: context.account.displayName)
  }
}
