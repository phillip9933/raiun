import Foundation
import RaiunCore
import UIKit

struct WorkflowFolderAccess: Sendable {
  let context: AccountSearchContext
  let scene: AppLockSceneState.ID
  fileprivate let revision: UUID
  fileprivate let connection: UUID
  fileprivate let signIn: UUID
  fileprivate let admission: AppLockController.Admission

  var account: CloudAccount {
    CloudAccount(
      id: context.account.id, server: context.account.server,
      displayName: context.account.displayName)
  }
}

struct WorkflowFolderProposal: Sendable {
  let binding: WorkflowFolderBinding
  fileprivate let destination: OrdinaryFolderDestination
  fileprivate let choice: ChosenScanDestination?
  fileprivate let replaces: UUID?
}

struct WorkflowScanFolder: Sendable {
  let binding: WorkflowFolderBinding
  let access: WorkflowFolderAccess
  let target: OrdinaryFolderDestination
}

extension AppStore {
  func workflowFolderAccess(_ context: AccountSearchContext, in scene: AppLockSceneState.ID) throws
    -> WorkflowFolderAccess
  {
    guard let revision = appLock.ownerSceneRevision(scene) else { throw CancellationError() }
    let access = WorkflowFolderAccess(
      context: context, scene: scene, revision: revision, connection: browsingConnectionRevision,
      signIn: browserSignInRevision, admission: try appLock.captureAdmission())
    try requireWorkflowFolderAccess(access)
    return access
  }

  func workflowFolderAccessIsCurrent(_ access: WorkflowFolderAccess) -> Bool {
    !loading && serverConnectionIsCurrent(access.context, in: access.scene)
      && appLock.accepts(access.admission)
      && appLock.ownerSceneRevision(access.scene) == access.revision
      && browsingConnectionRevision == access.connection && browserSignInRevision == access.signIn
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
  }

  func workflowFolderBindings(_ access: WorkflowFolderAccess) throws
    -> [WorkflowFolderBinding.Role: WorkflowFolderBinding]
  {
    try requireWorkflowFolderAccess(access)
    let settings = WorkflowFolderStore()
    var result: [WorkflowFolderBinding.Role: WorkflowFolderBinding] = [:]
    for role in WorkflowFolderBinding.Role.allCases {
      result[role] = try settings.read(role, account: access.account)
    }
    return result
  }

  func proposeWorkflowFolder(
    _ role: WorkflowFolderBinding.Role, access: WorkflowFolderAccess,
    choice: ChosenScanDestination? = nil
  )
    throws -> WorkflowFolderProposal
  {
    try requireWorkflowFolderAccess(access)
    guard folderSignInFailure == nil, let destination = choice?.target ?? folderDestination(),
      choice == nil
        || (choice?.scope.scene == access.scene && choice?.scope.session.id == access.context.id),
      scanDestinationIsCurrent(destination, choice: choice), scanSpaceIsCurrent(destination.space)
    else { throw WorkflowFolderError.unavailable }
    let binding = try WorkflowFolderBinding(
      role: role, account: access.account, space: destination.space, folder: destination.folder,
      folderID: destination.folderItemID)
    let existing = try WorkflowFolderStore().read(role, account: access.account)
    return WorkflowFolderProposal(
      binding: binding, destination: destination, choice: choice, replaces: existing?.id)
  }

  func saveWorkflowFolder(_ proposal: WorkflowFolderProposal, access: WorkflowFolderAccess)
    async throws
  {
    let binding = proposal.binding
    let current: @MainActor @Sendable () throws -> Void = { [weak self] in
      guard let self, self.scanDestinationIsCurrent(proposal.destination, choice: proposal.choice)
      else {
        throw CancellationError()
      }
      try self.requireWorkflowBinding(binding.role, revision: proposal.replaces, access: access)
    }
    _ = try await checkWorkflowFolder(binding, access: access, requireCurrent: current)
    try current()
    try WorkflowFolderStore().write(binding, account: access.account)
  }

  func openWorkflowFolder(_ binding: WorkflowFolderBinding, access: WorkflowFolderAccess)
    async throws
  {
    let current = workflowBindingAdmission(binding, access: access)
    let verified = try await checkWorkflowFolder(
      binding, access: access, includeChildren: true, requireCurrent: current)
    try current()
    try installWorkflowFolder(binding, verified: verified, context: access.context)
  }

  func prepareWorkflowScan(_ binding: WorkflowFolderBinding, access: WorkflowFolderAccess)
    async throws -> WorkflowScanFolder
  {
    guard binding.role == .inbox else { throw WorkflowFolderError.unavailable }
    let current = workflowBindingAdmission(binding, access: access)
    let scanRoute = try WorkflowScanUpload(
      binding: binding, name: "Scan.pdf", account: access.account)
    try current()
    let authorization = try await credential(access.context.account)
    try current()
    let client = makeClient(access.context.account)
    try await network {
      try await scanRoute.verifyDestination(
        using: client, credential: authorization, requireCurrent: { try await current() })
    }
    try current()
    let target = OrdinaryFolderDestination(
      session: access.context, space: binding.space, folder: binding.folder,
      folderName: binding.space.destinationLabel(for: binding.folder),
      folderItemID: binding.folderID)
    return WorkflowScanFolder(binding: binding, access: access, target: target)
  }

  func workflowScanIsCurrent(_ scan: WorkflowScanFolder) -> Bool {
    scan.binding.role == .inbox
      && (try? requireWorkflowBinding(.inbox, revision: scan.binding.id, access: scan.access))
        != nil
  }

  /// A first-time system camera prompt can briefly turn the same scene inactive.
  /// Renew only that scene's access, with the original account and local admission intact.
  func recheckWorkflowAfterCameraPermission(
    _ scan: WorkflowScanFolder, in scene: AppLockSceneState.ID
  ) async throws -> WorkflowScanFolder {
    let previous = scan.access
    guard scene == previous.scene, appLock.accepts(previous.admission),
      browserSignInRevision == previous.signIn, browsingConnectionRevision == previous.connection
    else { throw CancellationError() }
    let access = try workflowFolderAccess(previous.context, in: scene)
    return try await prepareWorkflowScan(scan.binding, access: access)
  }

  func workflowScanCredential(_ scan: WorkflowScanFolder) async throws -> AccessCredential {
    let current = workflowBindingAdmission(scan.binding, access: scan.access)
    try current()
    let authorization = try await credential(scan.access.context.account)
    try current()
    return authorization
  }

  private func requireWorkflowFolderAccess(_ access: WorkflowFolderAccess) throws {
    try Task.checkCancellation()
    guard workflowFolderAccessIsCurrent(access) else { throw CancellationError() }
  }

  private func requireWorkflowBinding(
    _ role: WorkflowFolderBinding.Role, revision: UUID?, access: WorkflowFolderAccess
  ) throws {
    try requireWorkflowFolderAccess(access)
    guard try WorkflowFolderStore().read(role, account: access.account)?.id == revision else {
      throw WorkflowFolderError.unavailable
    }
  }

  private func workflowBindingAdmission(
    _ binding: WorkflowFolderBinding, access: WorkflowFolderAccess
  ) -> @MainActor @Sendable () throws -> Void {
    { [weak self] in
      guard let self else { throw CancellationError() }
      try self.requireWorkflowBinding(binding.role, revision: binding.id, access: access)
    }
  }

  private func checkWorkflowFolder(
    _ binding: WorkflowFolderBinding, access: WorkflowFolderAccess, includeChildren: Bool = false,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> VerifiedWorkflowFolder {
    try requireCurrent()
    let credential = try await credential(access.context.account)
    try requireCurrent()
    let client = OpenCloudClient(
      account: access.account,
      transport: browsingTransport(
        access.context.account, admission: access.admission, requireCurrent: requireCurrent
      ).forFolderReads(at: binding.folder))
    let folder = try await network {
      try await client.verifyWorkflowFolder(
        binding, credential: credential, includeChildren: includeChildren,
        requireCurrent: { try await requireCurrent() })
    }
    try requireCurrent()
    return folder
  }
}
