import RaiunCore

extension AppStore {
  func refreshQuickNotePersonalOrigin(ownerScene: AppLockSceneState.ID?) async {
    guard !loading, case .loaded = spaceDiscovery,
      let access = try? openLocalTextDrafts(ownerScene: ownerScene),
      let context = searchContext()
    else { return }
    do {
      let account = context.account
      let cloud = makeClient(account).account
      let cache = try QuickNotePersonalOriginStore(library: FileLibraryDisk.root())
      guard let personal = draftHandoffPersonal else {
        try cache.removeAccount(account.id)
        return
      }
      let expected = try cache.origin(for: personal, account: cloud)
      if (try? cache.load(account: cloud))?.matchesLocation(expected) == true { return }
      // An authenticated inventory that disagrees with a stored root takes
      // precedence, including if the subsequent DAV verification fails.
      try cache.removeAccount(account.id)
      let admission = try appLock.captureAdmission()
      let check: @MainActor @Sendable () throws -> Void = {
        try Task.checkCancellation()
        guard self.isLocalTextDraftAccessCurrent(access), self.searchContextIsCurrent(context),
          self.handoffPersonalIsCurrent(personal)
        else { throw CancellationError() }
      }
      let transport = browsingTransport(account, admission: admission, requireCurrent: check)
      let client = OpenCloudClient(account: cloud, transport: transport)
      let authorization = try await credential(account)
      try check()
      try await checkedSearchResult(context: context) {
        try await client.verifyDraftHandoffRoot(personal, credential: authorization)
      }
      try check()
      try cache.save(personal, account: cloud)
    } catch {
      // This is an optional offline aid. If it is unavailable, Quick note
      // still requires an authenticated Personal origin before it can open.
    }
  }
}
