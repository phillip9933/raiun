import Foundation

/// A device-local choice of one exact ordinary folder for a Workflow role.
public struct WorkflowFolderBinding: Codable, Identifiable, Sendable {
  public enum Role: String, Codable, CaseIterable, Sendable { case inbox, documents }

  public let id: UUID
  public let role: Role
  public let accountID: String
  public let server: URL
  public let space: CloudSpace
  public let folder: URL
  public let folderID: String

  public init(role: Role, account: CloudAccount, space: CloudSpace, folder: URL, folderID: String)
    throws
  {
    id = UUID()
    self.role = role
    accountID = account.id
    server = account.server
    self.space = space
    self.folder = folder
    self.folderID = folderID
    try validate(for: account, role: role)
  }

  public func validate(for account: CloudAccount, role: Role) throws {
    guard self.role == role, !accountID.isEmpty, accountID.utf8.elementsEqual(account.id.utf8),
      server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      (space.isPersonal == true) != (space.isProject == true),
      [space.id, space.rootItemID, folderID].allSatisfy({ id in
        (1...4096).contains(id.utf8.count)
          && !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      })
    else { throw WorkflowFolderError.unavailable }
    try EndpointPolicy(server: server).resource(folder, in: space.davRoot)
    guard folder.cloudPathSegments.count - space.davRoot.cloudPathSegments.count <= 32
    else { throw WorkflowFolderError.unavailable }
  }
}

public struct VerifiedWorkflowFolder: Sendable {
  public let breadcrumbs: [SearchBreadcrumb]
  public let children: [CloudItem]?
}

public enum WorkflowFolderError: Error, Equatable, Sendable {
  case unavailable, notWritable
}

extension OpenCloudClient {
  /// Read only the saved path. Establish current Space, ancestor and folder identity before
  /// returning a browser location. Use the ordinary listing that keeps vault rows out of Files.
  public func verifyWorkflowFolder(
    _ binding: WorkflowFolderBinding, credential: AccessCredential, includeChildren: Bool = false,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> VerifiedWorkflowFolder {
    try binding.validate(for: account, role: binding.role)
    let reader = scoped(to: requireCurrent, requireExactResponseURL: true)
    let breadcrumbs = try await reader.verifiedOrdinaryFolderBreadcrumbs(
      binding.folder, expectedID: binding.folderID, in: binding.space,
      credential: credential, requiresCreationPermission: binding.role == .inbox,
      requiresWorkflowSpace: true)
    let children =
      if includeChildren {
        try await reader.listing(
          binding.folder, space: binding.space, children: true, expectedID: binding.folderID,
          credential: credential, requireExactSelf: true)
      } else {
        nil as [CloudItem]?
      }
    try await requireCurrent()
    return VerifiedWorkflowFolder(breadcrumbs: breadcrumbs, children: children)
  }
}
