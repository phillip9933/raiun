import Foundation
import UIKit

struct LocalOCNoteAccess: Identifiable, Sendable {
  let id = UUID()
  fileprivate let generation: UUID
  fileprivate let admission: AppLockController.Admission
  fileprivate let scene: AppLockSceneState.ID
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
}
