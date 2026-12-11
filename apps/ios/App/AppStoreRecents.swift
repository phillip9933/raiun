import Foundation
import RaiunCore

extension AppStore {
  func recentContext() -> AccountSearchContext? { searchContext() }

  func recentsAccountMatchesSelected(_ account: SavedAccount) -> Bool {
    guard contentIsReady, let selected = selectedAccount else { return false }
    return selected == account && selected.id.utf8.elementsEqual(account.id.utf8)
      && selected.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
  }

  /// Preview admission is account-scoped, independent of Files navigation.
  func requireRecentsAccount(_ account: SavedAccount, ticket: UUID? = nil) throws {
    try Task.checkCancellation()
    guard contentIsReady, !recoveryRequired, !recoveryInProgress, accounts.contains(account),
      recentsAccountMatchesSelected(account),
      ticket.map({ recents.isCurrent($0, account: account) }) ?? true
    else { throw AccountRecentsError.unavailable }
  }

  private func requireRecents(_ context: AccountSearchContext, ticket: UUID? = nil) throws {
    try requireRecentsAccount(context.account, ticket: ticket)
    guard searchContextIsCurrent(context) else { throw AccountRecentsError.unavailable }
  }

  func loadRecents(context: AccountSearchContext) async {
    guard searchContextIsCurrent(context) else { return }
    _ = await recents.run(
      account: context.account, current: { self.searchContextIsCurrent(context) },
      operation: { ticket in
        try self.requireRecents(context, ticket: ticket)
        let services = try self.recentsServices(account: context.account)
        let entries = try await services.disk.read(account: self.recentAccount(context.account))
        try self.requireRecents(context, ticket: ticket)
        self.recents.publish(entries)
        return true
      })
  }

  func forgetRecent(_ locator: RecentFileLocator, context: AccountSearchContext) async {
    guard searchContextIsCurrent(context), recents.contains(locator) else { return }
    _ = await recents.run(
      account: context.account, current: { self.searchContextIsCurrent(context) },
      operation: { ticket in
        try self.requireRecents(context, ticket: ticket)
        let services = try self.recentsServices(account: context.account)
        let entries = try await services.disk.forget(
          locator, account: self.recentAccount(context.account))
        try self.requireRecents(context, ticket: ticket)
        self.recents.publish(entries)
        return true
      })
  }

  func showRecent(_ locator: RecentFileLocator, context: AccountSearchContext) async -> Bool {
    guard searchContextIsCurrent(context), recents.contains(locator) else { return false }
    return await recents.run(
      account: context.account, current: { self.searchContextIsCurrent(context) },
      operation: { ticket in
        try self.requireRecents(context, ticket: ticket)
        let services = try self.recentsServices(account: context.account)
        let authorization = try await services.authorization()
        try self.requireRecents(context, ticket: ticket)
        let location = try await self.checkedSearchResult(context: context) {
          try await services.resolve(locator, authorization)
        }
        try self.requireRecents(context, ticket: ticket)
        try self.installSearchLocation(location, context: context)
        return true
      })
  }

  func recordPreview(_ receipt: LocalPreviewReceipt) {
    let request = receipt.request
    guard !isUITest, receipt.admission == recents.admissionTicket,
      recentsAccountIsCurrent(request.account)
    else { return }
    _ = recents.enqueue(
      account: request.account,
      current: {
        receipt.admission == self.recents.admissionTicket
          && self.recentsAccountIsCurrent(request.account)
      },
      operation: { ticket in
        try self.requireRecentsAccount(request.account, ticket: ticket)
        try request.admit()
        let services = try self.recentsServices(account: request.account)
        try self.requireRecentsAccount(request.account, ticket: ticket)
        let entries = try await services.disk.record(
          account: self.recentAccount(request.account), record: request.record,
          presentedAt: receipt.presentedAt)
        try self.requireRecentsAccount(request.account, ticket: ticket)
        self.recents.publish(entries)
        return true
      })
  }

  @discardableResult
  func presentLocalPreview(
    _ record: OfflineRecord, scopedHost: LocalPreviewPresentationHost? = nil,
    whileCurrent: @escaping @MainActor () -> Bool = { true }
  ) throws -> LocalPreviewLifetime {
    guard !isUITest else { throw AccountRecentsError.sampleAccount }
    guard whileCurrent() else { throw LocalPreviewError.unavailable }
    onlinePreview.browserContextChanged()
    guard let account = selectedAccount else { throw LocalPreviewError.unavailable }
    try requireRecentsAccount(account)
    let admission = recents.admissionTicket
    return try localPreview.present(
      record: record, account: account, admission: admission, scopedHost: scopedHost,
      current: {
        whileCurrent() && admission == self.recents.admissionTicket
          && self.recentsAccountIsCurrent(account)
      },
      fileURL: {
        try self.requireRecentsAccount(account)
        guard whileCurrent(), admission == self.recents.admissionTicket else {
          throw LocalPreviewError.unavailable
        }
        return try self.library.previewURL(record)
      },
      onPresented: { self.recordPreview($0) })
  }

  private func recentsAccountIsCurrent(_ account: SavedAccount) -> Bool {
    do {
      try requireRecentsAccount(account)
      return true
    } catch { return false }
  }

  func invalidateRecentsAdmission() {
    onlinePreview.cancel()
    localPreview.invalidate()
    recents.invalidate()
  }

  private func recentAccount(_ account: SavedAccount) -> CloudAccount {
    CloudAccount(id: account.id, server: account.server, displayName: account.displayName)
  }

  /// No disk tombstone until AccountRemovalStore has saved its durable intent.
  func drainRecents() async {
    onlinePreview.cancel()
    await localPreview.invalidateAndWait()
    await onlinePreview.drain()
    await recents.drain()
  }
}
