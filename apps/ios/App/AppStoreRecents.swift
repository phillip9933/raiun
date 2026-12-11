import Foundation
import RaiunCore

struct RecentFileOpenRequest: Identifiable, Sendable {
  let target: FileActionsTarget
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let admission: AppLockController.Admission

  var id: UUID { target.id }

  @MainActor
  func isCurrent(in store: AppStore, scene currentScene: AppLockSceneState.ID?) -> Bool {
    guard currentScene == scene,
      store.appLock.ownerSceneRevision(scene) == sceneRevision,
      store.appLock.accepts(admission)
    else { return false }
    return target.isCurrent(in: store)
  }
}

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
        let location = try await self.checkedRecentLocation(
          locator, context: context, ticket: ticket)
        try self.installSearchLocation(location, context: context)
        return true
      })
  }

  /// Resolves a recent file into a one-shot request for the normal Files open path.
  /// The callback runs synchronously after installing the verified parent listing so a
  /// compact Recents tab may navigate away without cancelling delivery of the request.
  func prepareRecentOpen(
    _ locator: RecentFileLocator, context: AccountSearchContext,
    scene: AppLockSceneState.ID,
    accept: @escaping @MainActor (RecentFileOpenRequest) -> Void
  ) async {
    guard searchContextIsCurrent(context), recents.contains(locator),
      let sceneRevision = appLock.ownerSceneRevision(scene),
      let admission = try? appLock.captureAdmission()
    else { return }

    _ = await recents.run(
      account: context.account,
      current: {
        self.recentOpenOwnerIsCurrent(
          context, scene: scene, sceneRevision: sceneRevision, admission: admission)
      },
      operation: { ticket in
        try await self.resolveAndAcceptRecentOpen(
          locator, context: context, ticket: ticket, scene: scene,
          sceneRevision: sceneRevision, admission: admission, accept: accept)
      })
  }

  private func resolveAndAcceptRecentOpen(
    _ locator: RecentFileLocator, context: AccountSearchContext, ticket: UUID,
    scene: AppLockSceneState.ID, sceneRevision: UUID, admission: AppLockController.Admission,
    accept: @escaping @MainActor (RecentFileOpenRequest) -> Void
  ) async throws -> Bool {
    let ownsRequest: @MainActor () -> Bool = { [self] in
      recentOpenOwnerIsCurrent(
        context, scene: scene, sceneRevision: sceneRevision, admission: admission)
        && recents.contains(locator)
    }
    let location = try await checkedRecentLocation(
      locator, context: context, ticket: ticket, whileAllowed: ownsRequest)
    guard location.accountID.utf8.elementsEqual(context.account.id.utf8),
      location.space.id.utf8.elementsEqual(locator.spaceID.utf8),
      location.item.id.utf8.elementsEqual(locator.resourceID.utf8),
      !location.item.isFolder, !location.item.isEncryptedBoundary,
      location.parentItems.filter({ $0 == location.item }).count == 1
    else { return false }

    try installSearchLocation(location, context: context)
    guard !Task.isCancelled, let installedContext = searchContext(),
      installedContext.account == context.account
    else { return false }

    let target = FileActionsTarget(
      session: installedContext, space: location.space, folder: location.parentFolder,
      item: location.item)
    let request = RecentFileOpenRequest(
      target: target, scene: scene, sceneRevision: sceneRevision, admission: admission)
    guard request.isCurrent(in: self, scene: scene) else { return false }
    accept(request)
    return true
  }

  private func recentOpenOwnerIsCurrent(
    _ context: AccountSearchContext, scene: AppLockSceneState.ID, sceneRevision: UUID,
    admission: AppLockController.Admission
  ) -> Bool {
    !Task.isCancelled && searchContextIsCurrent(context)
      && appLock.ownerSceneRevision(scene) == sceneRevision && appLock.accepts(admission)
  }

  private func checkedRecentLocation(
    _ locator: RecentFileLocator, context: AccountSearchContext, ticket: UUID,
    whileAllowed: @MainActor () -> Bool = { true }
  ) async throws -> SearchLocation {
    try requireRecents(context, ticket: ticket)
    guard whileAllowed() else { throw CancellationError() }
    let services = try recentsServices(account: context.account)
    let authorization = try await services.authorization()
    try requireRecents(context, ticket: ticket)
    guard whileAllowed() else { throw CancellationError() }
    let location = try await checkedSearchResult(context: context) {
      try await services.resolve(locator, authorization)
    }
    try requireRecents(context, ticket: ticket)
    guard whileAllowed() else { throw CancellationError() }
    return location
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
