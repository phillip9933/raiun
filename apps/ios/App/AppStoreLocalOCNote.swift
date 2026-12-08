import Foundation
import RaiunCore
import UIKit

struct LocalOCNoteAccess: Identifiable, Sendable {
  let id = UUID()
  fileprivate let generation: UUID
  fileprivate let admission: AppLockController.Admission
  fileprivate let scene: AppLockSceneState.ID

  func ownsScene(_ owner: AppLockSceneState.ID?) -> Bool { scene == owner }
}

struct CloudOCNoteSelection: Identifiable {
  var id: UUID { target.id }
  let access: LocalOCNoteAccess
  let target: FileActionsTarget

  static func usesNoteViewer(_ item: CloudItem) -> Bool {
    !item.isFolder && !item.isEncryptedBoundary && item.name.lowercased().hasSuffix(".ocnote")
  }
}

extension AppStore {
  func captureLocalOCNoteAccess(ownerScene: AppLockSceneState.ID?) throws -> LocalOCNoteAccess {
    let admission = try appLock.captureAdmission()
    guard let ownerScene else { throw CancellationError() }
    let access = LocalOCNoteAccess(
      generation: contextGeneration, admission: admission, scene: ownerScene)
    guard localOCNoteReadRevision(access) != nil else { throw CancellationError() }
    return access
  }

  /// UIKit may deactivate the owning scene while the document picker has focus.
  /// Opening the file and every later presentation require active admission.
  func localOCNoteAccessIsCurrent(_ access: LocalOCNoteAccess) -> Bool {
    !isUITest && contentIsReady && !recoveryRequired && !recoveryInProgress
      && contextGeneration == access.generation && appLock.accepts(access.admission)
      && UIApplication.shared.isProtectedDataAvailable
  }

  func localOCNoteReadRevision(_ access: LocalOCNoteAccess) -> UUID? {
    guard localOCNoteAccessIsCurrent(access), UIApplication.shared.applicationState == .active
    else { return nil }
    return appLock.ownerSceneRevision(access.scene)
  }

  func isLocalOCNoteReadCurrent(_ access: LocalOCNoteAccess, revision: UUID) -> Bool {
    localOCNoteReadRevision(access) == revision
  }

  func captureCloudOCNote(
    _ item: CloudItem, ownerScene: AppLockSceneState.ID?
  ) throws -> CloudOCNoteSelection {
    try TextEditorReader.validateCloudNoteSource(item)
    let access = try captureLocalOCNoteAccess(ownerScene: ownerScene)
    guard let session = searchContext(), let space = selectedSpace else {
      throw CancellationError()
    }
    let target = FileActionsTarget(session: session, space: space, folder: folder, item: item)
    let selection = CloudOCNoteSelection(access: access, target: target)
    guard cloudOCNoteIsCurrent(selection) else { throw CancellationError() }
    return selection
  }

  func cloudOCNoteIsCurrent(_ selection: CloudOCNoteSelection) -> Bool {
    localOCNoteAccessIsCurrent(selection.access) && selection.target.isCurrent(in: self)
  }

  func readCloudOCNote(_ selection: CloudOCNoteSelection, revision: UUID) async throws -> Data {
    try requireCloudOCNote(selection, revision: revision)
    let account = selection.target.session.account
    let item = selection.target.item
    let space = selection.target.space
    let reader = TextEditorReader(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    let credential = try await self.credential(account)
    try requireCloudOCNote(selection, revision: revision)
    let bytes = try await network {
      try await reader.readCloudNote(for: item, in: space, credential: credential)
    }
    try requireCloudOCNote(selection, revision: revision)
    return bytes
  }

  func requireCloudOCNote(_ selection: CloudOCNoteSelection, revision: UUID) throws {
    try Task.checkCancellation()
    guard cloudOCNoteIsCurrent(selection),
      isLocalOCNoteReadCurrent(selection.access, revision: revision)
    else { throw CancellationError() }
  }
}
