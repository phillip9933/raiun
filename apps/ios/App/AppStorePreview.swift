import Foundation
import RaiunCore

extension AppStore {
  func preview(
    _ item: CloudItem, canRetry: Bool = false,
    whileCurrent: @escaping @MainActor () -> Bool = { true }
  ) {
    do {
      try Task.checkCancellation()
      guard whileCurrent(), let session = searchContext(), let space = selectedSpace,
        items.contains(item), !item.isFolder, !item.isEncryptedBoundary
      else { throw OnlinePreviewError.unavailable }
      // Sample mode must stop before services, file ownership or credentials.
      guard !isUITest else { throw OnlinePreviewError.sampleAccount }
      try OnlinePreviewModel.validate(item)
      let target = OnlinePreviewTarget(session: session, item: item, space: space, folder: folder)
      let admission = recents.admissionTicket
      try onlinePreview.start(
        target: target, library: library, admission: admission, canRetry: canRetry,
        current: { whileCurrent() && self.onlinePreviewContextIsCurrent(target) },
        accountCurrent: {
          whileCurrent() && admission == self.recents.admissionTicket
            && self.recentsAccountMatchesSelected(session.account)
            && !self.recoveryRequired && !self.recoveryInProgress
            && self.accounts.contains(session.account)
        },
        services: { try self.onlinePreviewServices(target: target) },
        onPresented: { self.recordPreview($0) })
    } catch is CancellationError {
    } catch {
      onlinePreview.report(error, accountID: selectedAccount?.id)
    }
  }

  // Historical and cross-scene previews have their own admission and must never
  // be retried as the current file. Re-enter the ordinary file checks from scratch.
  func retryOnlinePreview(_ id: UUID) {
    guard !onlinePreview.busy, !onlinePreview.cleanupRequired,
      let target = onlinePreview.retryTarget,
      target.id == id
    else { return }
    guard onlinePreviewContextIsCurrent(target), !loading, folderSignInFailure == nil else {
      onlinePreview.report(OnlinePreviewError.unavailable, accountID: selectedAccount?.id)
      return
    }
    preview(target.item, canRetry: true)
  }

  func cancelOnlinePreview() { onlinePreview.cancel() }
  func retryPreviewCleanup() { onlinePreview.retryCleanup() }

  private func onlinePreviewContextIsCurrent(_ target: OnlinePreviewTarget) -> Bool {
    searchContextIsCurrent(target.session) && selectedSpace == target.space
      && Self.previewSameURL(folder, target.folder)
      && items.contains(target.item)
      && selectedAccount?.id.utf8.elementsEqual(target.session.account.id.utf8) == true
      && selectedAccount?.server.absoluteString.utf8.elementsEqual(
        target.session.account.server.absoluteString.utf8) == true
  }

  private func onlinePreviewServices(target: OnlinePreviewTarget) throws -> OnlinePreviewServices {
    guard !isUITest else { throw OnlinePreviewError.sampleAccount }
    #if DEBUG
      // DEV-LIMIT(IOS-013): No Release service override or sample-account bypass.
      if let services = onlinePreview.testServices { return services }
    #endif
    let account = target.session.account
    let admission = try appLock.captureAdmission()
    let transport = browsingTransport(account, admission: admission)
    let client = OpenCloudClient(account: makeClient(account).account, transport: transport)
    return OnlinePreviewServices(
      files: try PreviewFiles(root: FileLibraryDisk.root()),
      authorization: { try await self.credential(account) },
      checkedRequest: { try await client.checkedDownloadRequest(for: $0, in: $1, credential: $2) },
      downloader: transport.downloader(for: target.item.url, in: target.space.davRoot),
      presenter: localPreview)
  }

  private static func previewSameURL(_ left: URL?, _ right: URL?) -> Bool {
    switch (left, right) {
    case (nil, nil): true
    case (let left?, let right?): left.absoluteString.utf8.elementsEqual(right.absoluteString.utf8)
    default: false
    }
  }
}
