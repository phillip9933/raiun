import Foundation
import RaiunCore
import UniformTypeIdentifiers

struct TextEditingSession {
  let target: FileActionsTarget
  let scope: TextDraftScope
  let document: TextEditorDocument
  let saved: SavedTextDraft?
}

struct TextFileCopyReview: Identifiable, Sendable {
  let id = UUID()
  let destination: OrdinaryFolderDestination
  let kind: NewTextDraftKind
  fileprivate let access: NewTextDraftAccess
  fileprivate let target: FileActionsTarget
  fileprivate let document: TextEditorDocument
  fileprivate let ownerScene: AppLockSceneState.ID

  var originalName: String { document.item.name }
}

/// An in-memory snapshot for a separately confirmed, user-selected Files destination.
/// This does not grant permission to keep the ordinary editor open while inactive.
struct TextFilesCopyReview: Identifiable, Sendable {
  let id = UUID()
  fileprivate let access: LocalOCNoteAccess
  fileprivate let target: FileActionsTarget
  fileprivate let document: TextEditorDocument

  var originalName: String { document.item.name }
  func ownsScene(_ scene: AppLockSceneState.ID?) -> Bool { access.ownsScene(scene) }
}

enum TextEditingAdmissionError: LocalizedError {
  case unavailable, notQueued

  var errorDescription: String? {
    switch self {
    case .unavailable: "The file or account changed. Close the editor and open it again."
    case .notQueued: "The file could not be queued. Your draft is still saved."
    }
  }
}

extension AppStore {
  func textEditorSession(_ target: FileActionsTarget) async throws -> TextEditingSession {
    try requireTextEditingTarget(target)
    let account = target.session.account
    let scope = try TextDraftScope(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName),
      space: target.space, item: target.item)
    let reader = TextEditorReader(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    let credential = try await self.credential(account)
    try requireTextEditingTarget(target)
    let (item, space) = (target.item, target.space)
    let document = try await checkedSearchResult(context: target.session) {
      try await reader.read(for: item, in: space, credential: credential)
    }
    try requireTextEditingTarget(target)
    let saved = try TextDraftStore(library: FileLibraryDisk.root()).load(scope)
    return TextEditingSession(target: target, scope: scope, document: document, saved: saved)
  }

  func saveTextDraft(
    _ document: TextEditorDocument, session: TextEditingSession, revision: UUID?
  ) throws -> SavedTextDraft {
    try requireTextEditingTarget(session.target)
    return try TextDraftStore(library: FileLibraryDisk.root())
      .save(document, in: session.scope, expectedRevision: revision)
  }

  func discardTextDraft(_ draft: SavedTextDraft, session: TextEditingSession) throws {
    try requireTextEditingTarget(session.target)
    try TextDraftStore(library: FileLibraryDisk.root())
      .discard(session.scope, expectedRevision: draft.revision)
  }

  func queueTextSave(
    _ document: TextEditorDocument, session: TextEditingSession, draft: SavedTextDraft
  ) throws {
    let target = session.target
    try requireTextEditingTarget(target)
    let drafts = try TextDraftStore(library: FileLibraryDisk.root())
    guard let current = try drafts.load(session.scope), current.revision == draft.revision,
      current.baseETag.utf8.elementsEqual(document.baseETag.utf8),
      current.text.utf8.elementsEqual(document.text.utf8),
      current.hasUTF8BOM == document.hasUTF8BOM
    else { throw TextDraftError.changed }
    let account = target.session.account
    let scope = session.scope
    let revision = draft.revision
    let client = makeClient(account)
    let mimeType =
      UTType(filenameExtension: target.item.url.pathExtension)?.preferredMIMEType
      ?? "text/plain"
    let identifier = library.upload(
      generated: document.encodedBytes, maximumBytes: Int64(TextEditorDocument.maximumBytes),
      contentType: mimeType, name: target.item.name, destination: target.item.url,
      space: target.space, account: account, condition: .replace(expectedETag: document.baseETag),
      credential: { [weak self] in
        guard let self else { throw CancellationError() }
        try self.requireTextEditingTarget(target)
        let authorization = try await self.credential(account)
        try self.requireTextEditingTarget(target)
        let (item, space) = (target.item, target.space)
        _ = try await self.checkedSearchResult(context: target.session) {
          try await client.checkedDownloadRequest(for: item, in: space, credential: authorization)
        }
        try self.requireTextEditingTarget(target)
        return authorization
      },
      acknowledged: { [weak self] in
        do {
          try drafts.discard(scope, expectedRevision: revision)
        } catch TextDraftError.changed {
          // An editor saved a newer draft while these bytes were being uploaded.
        } catch {
          self?.library.message = "The file was saved. The local draft is still available."
        }
      })
    guard identifier != nil else { throw TextEditingAdmissionError.notQueued }
  }

  func reviewTextCopy(
    _ document: TextEditorDocument, session: TextEditingSession, ownerScene: AppLockSceneState.ID?
  ) throws -> TextFileCopyReview {
    let target = session.target
    try requireTextEditingTarget(target)
    guard let ownerScene, let kind = NewTextDraftKind(copyingTextNamed: document.item.name),
      target.matches(document.item),
      document.baseETag.utf8.elementsEqual(session.document.baseETag.utf8),
      let destination = folderDestination()
    else { throw TextEditingAdmissionError.unavailable }
    let review = TextFileCopyReview(
      destination: destination, kind: kind, access: try openLocalTextDrafts(ownerScene: ownerScene),
      target: target, document: document, ownerScene: ownerScene)
    guard textCopyIsCurrent(review) else { throw UploadAdmissionError.destinationChanged }
    return review
  }

  func textCopyIsCurrent(_ review: TextFileCopyReview) -> Bool {
    let target = review.target
    let destination = review.destination
    guard let sourceFolder = target.folder else { return false }
    return target.isCurrent(in: self) && isLocalTextDraftAccessCurrent(review.access)
      && folderDestinationIsCurrent(destination)
      && FileVersionsContext.sameURL(sourceFolder, destination.folder)
      && FileVersionsContext.sameSpace(target.space, destination.space)
  }

  func saveTextCopy(_ review: TextFileCopyReview, basename: String) async throws
    -> ScanBatchUpload.Outcome
  {
    let filename = try NewTextDraftStore.copyFilename(
      basename, kind: review.kind, differentFrom: review.originalName)
    let requireOrigin: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard self.textCopyIsCurrent(review) else { throw UploadAdmissionError.destinationChanged }
    }
    try requireOrigin()
    let destination = review.destination
    let url = try makeClient(destination.session.account).childURL(
      name: filename, parent: destination.folder, in: destination.space)
    guard !FileVersionsContext.sameURL(url, review.target.item.url) else {
      throw NewTextDraftError.invalidFilename
    }
    let session = try await prepareNewTextDraft(
      in: destination, ownerScene: review.ownerScene, kind: review.kind)
    try requireOrigin()
    let saved = try saveLocalTextCopy(review.document, basename: basename, session: session)
    do {
      let upload = try reviewDraftUpload(session, revision: saved.summary.revision)
      return try await uploadDraft(upload, session: session, requireOrigin: requireOrigin)
    } catch {
      // The copy is already in protected storage and can be opened from Offline.
      return .notSent
    }
  }

  func reviewTextFilesCopy(
    text: String, session: TextEditingSession, resolvedDraftRevision: UUID? = nil,
    ownerScene: AppLockSceneState.ID?
  ) throws -> TextFilesCopyReview {
    try requireTextEditingTarget(session.target)
    let original = session.document
    guard session.target.matches(original.item), let expectedETag = session.target.item.etag,
      original.baseETag.utf8.elementsEqual(expectedETag.utf8),
      OCNoteExport.textSuffix(for: original.item.name) != nil
    else { throw TextEditingAdmissionError.unavailable }
    if let saved = session.saved {
      let requiresReview =
        !saved.baseETag.utf8.elementsEqual(original.baseETag.utf8)
        || !saved.originalURL.absoluteString.utf8.elementsEqual(
          session.target.item.url.absoluteString.utf8)
        || saved.hasUTF8BOM != original.hasUTF8BOM
      guard !requiresReview || resolvedDraftRevision == saved.revision else {
        throw TextEditingAdmissionError.unavailable
      }
    }
    let review = TextFilesCopyReview(
      access: try captureLocalOCNoteAccess(ownerScene: ownerScene), target: session.target,
      document: try original.replacingText(text))
    guard textFilesCopyReadRevision(review) != nil else { throw CancellationError() }
    return review
  }

  /// A picker may temporarily own focus; only an active scene can confirm a write.
  func textFilesCopyIsCurrent(_ review: TextFilesCopyReview) -> Bool {
    localOCNoteAccessIsCurrent(review.access) && review.target.isCurrent(in: self)
      && review.target.matches(review.document.item)
  }

  func textFilesCopyReadRevision(_ review: TextFilesCopyReview) -> UUID? {
    guard textFilesCopyIsCurrent(review) else { return nil }
    return localOCNoteReadRevision(review.access)
  }

  /// `basename` is the complete filename, including the original TXT/Markdown suffix.
  /// The caller must revoke its attempt on cancel, background, scene or account changes.
  /// After picker dismissal it must obtain a new active revision and explicit confirmation.
  func saveTextFilesCopy(
    _ review: TextFilesCopyReview, basename: String, selection: [URL], revision: UUID,
    requireCurrentAttempt: @escaping @Sendable () throws -> Void
  ) async throws -> String {
    try requireTextFilesCopy(review, revision: revision)
    try requireCurrentAttempt()
    let saved = try await networkMutation(
      {
        try await self.writeTextFilesCopy(
          review, basename: basename, selection: selection, revision: revision,
          requireCurrentAttempt: requireCurrentAttempt)
      }, onRetired: { _ in OCNoteExportError.publishUncertain })
    do {
      try requireTextFilesCopy(review, revision: revision)
      try requireCurrentAttempt()
    } catch {
      throw OCNoteExportError.publishUncertain
    }
    return saved
  }

  private func writeTextFilesCopy(
    _ review: TextFilesCopyReview, basename: String, selection: [URL], revision: UUID,
    requireCurrentAttempt: @escaping @Sendable () throws -> Void
  ) async throws -> String {
    try await OCNoteExport.saveText(
      document: review.document, basename: basename, selection: selection,
      requireCurrentScene: { try self.requireTextFilesCopy(review, revision: revision) },
      requireCurrentAttempt: requireCurrentAttempt)
  }

  private func requireTextFilesCopy(_ review: TextFilesCopyReview, revision: UUID) throws {
    try Task.checkCancellation()
    try requireTextEditingTarget(review.target)
    guard textFilesCopyReadRevision(review) == revision else { throw CancellationError() }
  }

  private func requireTextEditingTarget(_ target: FileActionsTarget) throws {
    try Task.checkCancellation()
    guard !isUITest, !target.item.isFolder, !target.item.isEncryptedBoundary,
      target.isCurrent(in: self)
    else { throw TextEditingAdmissionError.unavailable }
  }
}
