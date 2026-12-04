import Foundation
import RaiunCore
import UIKit

extension AppStore {
  func previewVersion(
    _ selection: FileVersionPreviewSelection, current: @escaping @MainActor () -> Bool
  ) {
    do {
      try requireVersionPreview(selection, current: current)
      let target = selection.target
      let admission = recents.admissionTicket
      try onlinePreview.start(
        target: target, library: library, admission: admission,
        current: { self.versionPreviewIsCurrent(selection, current: current) },
        accountCurrent: {
          admission == self.recents.admissionTicket
            && self.versionPreviewIsCurrent(selection, current: current)
        },
        services: { try self.versionPreviewServices(selection, current: current) },
        // Historical content must not be recorded as opening the current file.
        onPresented: { _ in })
    } catch is CancellationError {
    } catch {
      onlinePreview.report(error, accountID: selection.context.session.account.id)
    }
  }

  private func versionPreviewServices(
    _ selection: FileVersionPreviewSelection, current: @escaping @MainActor () -> Bool
  ) throws -> OnlinePreviewServices {
    try requireVersionPreview(selection, current: current)
    let account = selection.context.session.account
    let listing = selection.listing
    let version = selection.version
    let client = FileVersionContentClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    return OnlinePreviewServices(
      files: try PreviewFiles(root: FileLibraryDisk.root()),
      authorization: { try await self.credential(account) },
      checkedRequest: { item, space, credential in
        guard FileVersionsContext.sameCapturedItem(item, selection.target.item),
          FileVersionsContext.sameSpace(space, selection.context.space)
        else { throw OnlinePreviewError.unavailable }
        return try await self.checkedVersionPreviewRequest(
          selection, credential: credential, current: current,
          prepare: { try await client.prepare(version, from: listing, credential: $0) })
      }, downloader: FileDownloader(), presenter: localPreview)
  }

  /// The account registry owns metadata work; the existing preview account task owns body/lifetime.
  func checkedVersionPreviewRequest(
    _ selection: FileVersionPreviewSelection, credential: AccessCredential,
    current: @MainActor () -> Bool,
    prepare: @escaping @Sendable (AccessCredential) async throws -> FileVersionContentPlan
  ) async throws -> URLRequest {
    try requireVersionPreview(selection, current: current)
    let plan: FileVersionContentPlan
    do { plan = try await network { try await prepare(credential) } } catch {
      try requireVersionPreview(selection, current: current)
      throw error
    }
    try requireVersionPreview(selection, current: current)
    guard plan.accountID.utf8.elementsEqual(selection.context.session.account.id.utf8),
      FileVersionsContext.sameSpace(plan.space, selection.context.space),
      FileVersionsContext.sameSource(plan.item, selection.context.item)
    else { throw FileVersionContentError.staleSelection }
    guard FileVersionPreviewSelection.sameVersion(plan.version, selection.version),
      plan.expectedLength == selection.target.item.size,
      plan.expectedETag.utf8.elementsEqual((selection.target.item.etag ?? "").utf8)
    else { throw FileVersionContentError.staleSelection }
    return try plan.downloadRequest(credential: credential)
  }

  private func versionPreviewIsCurrent(
    _ selection: FileVersionPreviewSelection, current: @MainActor () -> Bool
  ) -> Bool {
    current() && !isUITest && fileVersionsContextIsCurrent(selection.context)
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
  }

  private func requireVersionPreview(
    _ selection: FileVersionPreviewSelection, current: @MainActor () -> Bool
  ) throws {
    try Task.checkCancellation()
    guard !isUITest else { throw OnlinePreviewError.sampleAccount }
    guard versionPreviewIsCurrent(selection, current: current) else {
      throw OnlinePreviewError.unavailable
    }
    try OnlinePreviewModel.validate(selection.target.item)
  }
}
