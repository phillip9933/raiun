import Foundation
import RaiunCore

struct OfflineMarkdownCopy {
  let record: OfflineRecord
  let access: LocalOCNoteAccess
  let revision: UUID
}

extension AppStore {
  func readOfflineMarkdown(_ target: FileActionsTarget, ownerScene: AppLockSceneState.ID?)
    async throws -> (OfflineMarkdownCopy, TextEditorDocument)
  {
    try Task.checkCancellation()
    let item = target.item
    let account = target.session.account
    guard target.isCurrent(in: self), !item.isFolder, !item.isEncryptedBoundary,
      MarkdownPreviewBlock.supports(fileName: item.name), let tag = item.etag,
      let record = library.offline.first(where: { candidate in
        candidate.accountID.utf8.elementsEqual(account.id.utf8)
          && candidate.spaceID.utf8.elementsEqual(target.space.id.utf8)
          && candidate.item.id.utf8.elementsEqual(item.id.utf8)
          && candidate.item.url.absoluteString.utf8.elementsEqual(item.url.absoluteString.utf8)
          && candidate.item.etag?.utf8.elementsEqual(tag.utf8) == true
          && candidate.item.size == item.size
      })
    else { throw TextEditingAdmissionError.unavailable }
    let access = try captureLocalOCNoteAccess(ownerScene: ownerScene)
    guard let revision = localOCNoteReadRevision(access) else { throw CancellationError() }
    let copy = OfflineMarkdownCopy(record: record, access: access, revision: revision)
    let admission = try appLock.captureAdmission()
    let root = try library.offlineInspectionRoot(accountID: record.accountID, admission: admission)
    let bytes = try await network {
      try OfflineCatalog(root: root).readSavedCopy(
        record, accountID: record.accountID, maximumBytes: TextEditorDocument.maximumBytes,
        allowEmpty: true)
    }
    guard isOfflineMarkdownCurrent(copy, target: target) else { throw CancellationError() }
    return (copy, try TextEditorDocument(item: item, bytes: bytes, verifiedETag: tag))
  }

  func isOfflineMarkdownCurrent(_ copy: OfflineMarkdownCopy, target: FileActionsTarget) -> Bool {
    target.isCurrent(in: self) && isLocalOCNoteReadCurrent(copy.access, revision: copy.revision)
      && library.isAccountAdmitted(copy.record.accountID) && library.offline.contains(copy.record)
  }
}
