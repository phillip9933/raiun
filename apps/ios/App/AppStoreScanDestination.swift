import Foundation
import RaiunCore
import UIKit

extension CloudSpace {
  /// Display the selected Space and folders without leaking the DAV root identifier.
  func destinationLabel(for folder: URL) -> String {
    let title = isPersonal == true && isProject != true ? String(localized: "Personal") : name
    let path = folder.pathComponents.dropFirst(davRoot.pathComponents.count)
    return ([title] + path).joined(separator: " / ")
  }
}

struct ScanDestinationScope: Identifiable, Sendable {
  let id = UUID()
  let origin: OrdinaryFolderDestination?
  let session: AccountSearchContext
  let scene: AppLockSceneState.ID
  fileprivate let revision: UUID
  fileprivate let admission: AppLockController.Admission
  fileprivate let isFolderBackupSettings: Bool
}

struct ScanFolderCandidate: Identifiable, Sendable {
  let id = UUID()
  let space: CloudSpace
  let url: URL
  let name: String
  let itemID: String

  init(root space: CloudSpace) {
    self.space = space
    url = space.davRoot
    name = space.destinationLabel(for: space.davRoot)
    itemID = space.rootItemID
  }

  init?(child: CloudItem, in parent: Self, expectedURL: URL) {
    guard child.isFolder, !child.isEncryptedBoundary, !child.id.isEmpty,
      child.id.utf8.count <= 4_096,
      !child.id.utf8.elementsEqual(parent.itemID.utf8),
      let listed = URLComponents(url: child.url, resolvingAgainstBaseURL: false),
      let expected = URLComponents(url: expectedURL, resolvingAgainstBaseURL: false),
      listed.scheme == expected.scheme, listed.host == expected.host, listed.port == expected.port,
      listed.user == nil, listed.password == nil, listed.query == nil, listed.fragment == nil,
      listed.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).utf8
        .elementsEqual(
          expected.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).utf8)
    else { return nil }
    space = parent.space
    url = child.url
    name = child.name
    itemID = child.id
  }
}

struct ChosenScanDestination: Identifiable, Sendable {
  let scope: ScanDestinationScope
  let target: OrdinaryFolderDestination
  fileprivate let workflow: WorkflowScanFolder?

  var id: UUID { target.id }

  fileprivate init(
    scope: ScanDestinationScope, target: OrdinaryFolderDestination,
    workflow: WorkflowScanFolder? = nil
  ) {
    self.scope = scope
    self.target = target
    self.workflow = workflow
  }
}

extension AppStore {
  func chooseWorkflowScanDestination(_ scan: WorkflowScanFolder) throws -> ChosenScanDestination {
    guard workflowScanIsCurrent(scan) else { throw CancellationError() }
    let scope = try settingsScanDestinationScope(
      session: scan.access.context, scene: scan.access.scene)
    return ChosenScanDestination(scope: scope, target: scan.target, workflow: scan)
  }

  func resumeWorkflowScanAfterCameraPermission(
    _ destination: ChosenScanDestination, in scene: AppLockSceneState.ID
  ) async throws -> ChosenScanDestination {
    guard let scan = destination.workflow else { throw CancellationError() }
    let verified = try await recheckWorkflowAfterCameraPermission(scan, in: scene)
    return try chooseWorkflowScanDestination(verified)
  }

  func scanDestinationScope(
    origin: OrdinaryFolderDestination, scene: AppLockSceneState.ID
  ) throws -> ScanDestinationScope {
    guard folderDestinationIsCurrent(origin), let revision = appLock.activeSceneRevision(scene)
    else { throw CancellationError() }
    return ScanDestinationScope(
      origin: origin, session: origin.session, scene: scene, revision: revision,
      admission: try appLock.captureAdmission(), isFolderBackupSettings: false)
  }

  func workflowPickerScope(_ access: WorkflowFolderAccess) throws -> ScanDestinationScope {
    guard workflowFolderAccessIsCurrent(access) else { throw CancellationError() }
    return try settingsScanDestinationScope(session: access.context, scene: access.scene)
  }

  func cameraBackupDestinationScope(scene: AppLockSceneState.ID) throws -> ScanDestinationScope {
    guard let session = searchContext() else { throw CancellationError() }
    return try settingsScanDestinationScope(session: session, scene: scene)
  }

  func folderBackupDestinationScope(
    session: AccountSearchContext, scene: AppLockSceneState.ID
  ) throws -> ScanDestinationScope {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    return try settingsScanDestinationScope(
      session: session, scene: scene, isFolderBackupSettings: true)
  }

  private func settingsScanDestinationScope(
    session: AccountSearchContext, scene: AppLockSceneState.ID,
    isFolderBackupSettings: Bool = false
  ) throws -> ScanDestinationScope {
    try Task.checkCancellation()
    guard !isUITest, !loading, let revision = appLock.ownerSceneRevision(scene)
    else { throw CancellationError() }
    let scope = ScanDestinationScope(
      origin: nil, session: session, scene: scene, revision: revision,
      admission: try appLock.captureAdmission(), isFolderBackupSettings: isFolderBackupSettings)
    guard scanDestinationScopeIsCurrent(scope) else { throw CancellationError() }
    return scope
  }

  func folderBackupDestinationScopeIsCurrent(_ scope: ScanDestinationScope) -> Bool {
    scope.isFolderBackupSettings && scope.origin == nil && scanDestinationScopeIsCurrent(scope)
  }

  /// Only the local form survives a temporary interruption. A previously
  /// selected destination still needs its original, uninterrupted scene.
  func folderBackupFormIsCurrent(_ scope: ScanDestinationScope) -> Bool {
    scope.isFolderBackupSettings && scope.origin == nil && !folderBackupRuns.running
      && !loading && appLock.accepts(scope.admission)
      && appLock.sceneIsActive(scope.scene) && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
      && (try? folderBackupsAccount(scope.session)) != nil
  }

  func scanDestinationScopeIsCurrent(_ scope: ScanDestinationScope) -> Bool {
    if let origin = scope.origin {
      return folderDestinationIsCurrent(origin) && appLock.accepts(scope.admission)
        && appLock.activeSceneRevision(scope.scene) == scope.revision
    }
    return !isUITest && !loading && searchContextIsCurrent(scope.session)
      && (!scope.isFolderBackupSettings || !folderBackupRuns.running)
      && selectedAccount?.id.utf8.elementsEqual(scope.session.account.id.utf8) == true
      && selectedAccount.map({
        FileVersionsContext.sameURL($0.server, scope.session.account.server)
      })
        == true
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
      && appLock.accepts(scope.admission)
      && appLock.ownerSceneRevision(scope.scene) == scope.revision
  }

  func scanDestinationIsCurrent(
    _ destination: OrdinaryFolderDestination, choice: ChosenScanDestination?
  ) -> Bool {
    guard let choice else { return folderDestinationIsCurrent(destination) }
    guard choice.target.id == destination.id, scanDestinationScopeIsCurrent(choice.scope)
    else { return false }
    if let workflow = choice.workflow { return workflowScanIsCurrent(workflow) }
    return scanSpaceIsCurrent(destination.space)
  }

  func scanDestinationBeforeSubmit(
    _ destination: OrdinaryFolderDestination, choice: ChosenScanDestination?
  ) -> FileUploadStart? {
    guard let choice else { return nil }
    return { [weak self] in
      guard let self, self.scanDestinationIsCurrent(destination, choice: choice)
      else { throw CancellationError() }
    }
  }

  func scanDestinationRoots(_ scope: ScanDestinationScope) throws -> [ScanFolderCandidate] {
    guard scanDestinationScopeIsCurrent(scope) else { throw CancellationError() }
    return spaces.filter { scanSpaceIsCurrent($0) }.map(ScanFolderCandidate.init(root:))
  }

  func workflowScanUpload(
    _ choice: ChosenScanDestination?, destination: OrdinaryFolderDestination, name: String
  ) throws -> WorkflowScanUpload? {
    guard let choice, let scan = choice.workflow else { return nil }
    guard scanDestinationIsCurrent(destination, choice: choice) else { throw CancellationError() }
    return try WorkflowScanUpload(binding: scan.binding, name: name, account: scan.access.account)
  }

  func scanDestinationFolders(
    in parent: ScanFolderCandidate, scope: ScanDestinationScope
  ) async throws -> [ScanFolderCandidate] {
    let account = scope.session.account
    let client = makeClient(account)
    let authorization = try await scanDestinationCredential(
      scope: scope, folder: parent.url, itemID: parent.itemID, space: parent.space, client: client)
    let rows = try await network {
      try await self.requireScanDestination(scope, space: parent.space)
      return try await client.children(
        in: parent.space, folder: parent.url, credential: authorization)
    }
    try requireScanDestination(scope, space: parent.space)
    guard rows.count <= 512 else { throw CloudError.responseTooLarge }
    return rows.compactMap { row in
      guard let exact = try? client.childURL(name: row.name, parent: parent.url, in: parent.space),
        let candidate = ScanFolderCandidate(child: row, in: parent, expectedURL: exact),
        (try? client.childURL(name: "Scan.pdf", parent: row.url, in: parent.space)) != nil
      else { return nil }
      return candidate
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  func chooseScanDestination(
    _ folder: ScanFolderCandidate, scope: ScanDestinationScope
  ) async throws -> ChosenScanDestination {
    let client = makeClient(scope.session.account)
    _ = try await scanDestinationCredential(
      scope: scope, folder: folder.url, itemID: folder.itemID, space: folder.space, client: client)
    try requireScanDestination(scope, space: folder.space)
    let destination = OrdinaryFolderDestination(
      session: scope.session, space: folder.space, folder: folder.url,
      folderName: folder.name, folderItemID: folder.itemID)
    return ChosenScanDestination(scope: scope, target: destination)
  }

  func createBackupPickerFolder(
    name: String, in parent: ScanFolderCandidate, scope: ScanDestinationScope,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> ScanFolderCandidate {
    try requireScanDestination(scope, space: parent.space)
    try await requireCurrent()
    let client = makeClient(scope.session.account)
    let expected = try client.childURL(name: name, parent: parent.url, in: parent.space)
    let authorization = try await scanDestinationCredential(
      scope: scope, folder: parent.url, itemID: parent.itemID, space: parent.space, client: client)
    let created = try await network {
      try await client.createVerifiedFolder(
        name: name, parent: parent.url, expectedParentID: parent.itemID, in: parent.space,
        credential: authorization,
        requireCurrent: {
          try await self.requireScanDestination(scope, space: parent.space)
          try await requireCurrent()
        })
    }
    do {
      try requireScanDestination(scope, space: parent.space)
      try await requireCurrent()
      guard let candidate = ScanFolderCandidate(child: created, in: parent, expectedURL: expected)
      else { throw CloudError.invalidResponse }
      return candidate
    } catch {
      throw VerifiedFolderCreationError.outcomeUncertain
    }
  }

  func scanDestinationCredential(
    for choice: ChosenScanDestination, client: OpenCloudClient
  ) async throws -> AccessCredential {
    if let workflow = choice.workflow {
      guard scanDestinationIsCurrent(choice.target, choice: choice) else {
        throw CancellationError()
      }
      let credential = try await workflowScanCredential(workflow)
      guard scanDestinationIsCurrent(choice.target, choice: choice) else {
        throw CancellationError()
      }
      return credential
    }
    return try await scanDestinationCredential(
      scope: choice.scope, folder: choice.target.folder, itemID: choice.target.folderItemID,
      space: choice.target.space, client: client)
  }

  private func scanDestinationCredential(
    scope: ScanDestinationScope, folder: URL, itemID: String, space: CloudSpace,
    client: OpenCloudClient
  ) async throws -> AccessCredential {
    try requireScanDestination(scope, space: space)
    let authorization = try await credential(scope.session.account)
    try requireScanDestination(scope, space: space)
    try await network {
      try await self.requireScanDestination(scope, space: space)
      // Reuse the fresh Graph Space and exact ordinary DAV ancestor proof.
      try await client.verifyNewTextDraftFolder(
        folder, expectedID: itemID, in: space, credential: authorization)
    }
    try requireScanDestination(scope, space: space)
    return authorization
  }

  private func requireScanDestination(_ scope: ScanDestinationScope, space: CloudSpace) throws {
    try Task.checkCancellation()
    guard scanDestinationScopeIsCurrent(scope), scanSpaceIsCurrent(space)
    else { throw CancellationError() }
  }

  func scanSpaceIsCurrent(_ space: CloudSpace) -> Bool {
    guard space.isPersonal == true || space.isProject == true else { return false }
    let matches = spaces.filter { $0.id.utf8.elementsEqual(space.id.utf8) }
    guard matches.count == 1, let match = matches.first else { return false }
    return FileVersionsContext.sameSpace(match, space)
      && (match.isPersonal == true || match.isProject == true)
  }
}
