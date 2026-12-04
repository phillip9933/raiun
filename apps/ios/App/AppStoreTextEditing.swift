import Foundation
import RaiunCore
import UniformTypeIdentifiers

struct TextEditingSession {
  let target: FileActionsTarget
  let scope: TextDraftScope
  let document: TextEditorDocument
  let saved: SavedTextDraft?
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

  private func requireTextEditingTarget(_ target: FileActionsTarget) throws {
    try Task.checkCancellation()
    guard !isUITest, !target.item.isFolder, !target.item.isEncryptedBoundary,
      target.isCurrent(in: self)
    else { throw TextEditingAdmissionError.unavailable }
  }
}
