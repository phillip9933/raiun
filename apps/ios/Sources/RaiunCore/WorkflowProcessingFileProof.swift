import Foundation

extension OpenCloudClient {
  /// Unlike the journal's source fields, this DAV check establishes the current exact version.
  public func verifyWorkflowProcessingSource(
    _ job: WorkflowProcessingJob, inbox: WorkflowFolderBinding, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    guard workflowExact(job.source.space, inbox.space.id) else {
      throw WorkflowProcessingError.staleReview
    }
    let reader = scoped(to: requireCurrent, requireExactResponseURL: true)
    let url = try await reader.workflowInboxItem(
      job.source.path, inbox: inbox, credential: credential, requireCurrent: requireCurrent)
    let expected = try Self.strongETag(job.source.etag)
    let current = try await reader.workflowFile(
      url, id: job.source.resourceId, space: inbox.space, credential: credential)
    guard workflowExact(try Self.strongETag(current.etag), expected) else {
      throw WorkflowProcessingError.staleReview
    }
    try await requireCurrent()
  }

  /// The Inbox and shallower ancestors were admitted by the queue refresh.
  public func verifyWorkflowProcessingNestedParent(
    _ path: String, inbox: WorkflowFolderBinding, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    let relative = try workflowInboxRelative(path, binding: inbox)
    let reader = scoped(to: requireCurrent, requireExactResponseURL: true)
    var folder = inbox.folder
    for segment in relative {
      folder = try childURL(name: segment, parent: folder, in: inbox.space)
    }
    try await reader.requireWorkflowOrdinaryFolder(
      folder, space: inbox.space, credential: credential)
    try await requireCurrent()
  }

  public func verifyWorkflowProcessingDuplicate(
    _ path: String, inbox: WorkflowFolderBinding, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    let reader = scoped(to: requireCurrent, requireExactResponseURL: true)
    let url = try await reader.workflowInboxItem(
      path, inbox: inbox, credential: credential, requireCurrent: requireCurrent)
    _ = try await reader.workflowFile(url, id: nil, space: inbox.space, credential: credential)
    try await requireCurrent()
  }

  /// Require create permission and a literal 404 at the selected direct filing target.
  public func verifyWorkflowProcessingTargetAbsent(
    _ target: String, documents: WorkflowFolderBinding, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    try documents.validate(for: account, role: .documents)
    let reader = scoped(to: requireCurrent, requireExactResponseURL: true)
    _ = try await reader.verifiedOrdinaryFolderBreadcrumbs(
      documents.folder, expectedID: documents.folderID, in: documents.space,
      credential: credential, requiresCreationPermission: true, requiresWorkflowSpace: true)
    let url = try workflowTarget(target, documents: documents)
    try await reader.requireWorkflowAbsence(url, space: documents.space, credential: credential)
    try await requireCurrent()
  }

  /// Read the existing approved file by exact path and same-Space resource ID.
  public func verifyWorkflowProcessingFilingDestination(
    _ approval: WorkflowProcessingApproval, documents: WorkflowFolderBinding,
    credential: AccessCredential, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    guard workflowExact(approval.source.space, documents.space.id) else {
      throw WorkflowProcessingError.configurationMismatch
    }
    let reader = scoped(to: requireCurrent, requireExactResponseURL: true)
    _ = try await reader.verifyWorkflowFolder(
      documents, credential: credential, requireCurrent: requireCurrent)
    let url = try workflowTarget(approval.target, documents: documents)
    _ = try await reader.workflowFile(
      url, id: approval.source.resourceId, space: documents.space, credential: credential)
    try await requireCurrent()
  }

  public func verifyWorkflowProcessingFilingSourceAbsent(
    _ approval: WorkflowProcessingApproval, inbox: WorkflowFolderBinding,
    credential: AccessCredential, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    guard workflowExact(approval.source.space, inbox.space.id) else {
      throw WorkflowProcessingError.staleReview
    }
    let reader = scoped(to: requireCurrent, requireExactResponseURL: true)
    let url = try await reader.workflowInboxItem(
      approval.source.path, inbox: inbox, credential: credential, requireCurrent: requireCurrent)
    try await reader.requireWorkflowAbsence(url, space: inbox.space, credential: credential)
    try await requireCurrent()
  }

  private func workflowInboxRelative(_ path: String, binding: WorkflowFolderBinding) throws
    -> ArraySlice<String>
  {
    try binding.validate(for: account, role: .inbox)
    let base = try WorkflowProcessingPath(binding: binding)
    let candidate = try WorkflowProcessingPath(path)
    guard base.contains(candidate) else { throw WorkflowProcessingError.staleReview }
    return candidate.segments.dropFirst(base.segments.count)
  }

  private func workflowInboxItem(
    _ path: String, inbox: WorkflowFolderBinding, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> URL {
    let relative = try workflowInboxRelative(path, binding: inbox)
    _ = try await verifyWorkflowFolder(
      inbox, credential: credential, requireCurrent: requireCurrent)
    var parent = inbox.folder
    for name in relative.dropLast() {
      parent = try childURL(name: name, parent: parent, in: inbox.space)
      try await requireWorkflowOrdinaryFolder(parent, space: inbox.space, credential: credential)
    }
    guard let filename = relative.last else { throw WorkflowProcessingError.staleReview }
    return try childURL(name: filename, parent: parent, in: inbox.space)
  }

  private func requireWorkflowOrdinaryFolder(
    _ url: URL, space: CloudSpace, credential: AccessCredential
  ) async throws {
    let rows = try await listing(
      url, space: space, children: false, expectedID: nil, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true)
    guard rows.count == 1, rows[0].isFolder else { throw WorkflowProcessingError.staleReview }
  }

  private func workflowTarget(_ target: String, documents: WorkflowFolderBinding) throws -> URL {
    let parent = try WorkflowProcessingPath(binding: documents)
    let path = try WorkflowProcessingPath(target)
    guard parent.contains(path, direct: true), let name = path.segments.last,
      try workflowExact(parent.destination(name).value, target)
    else { throw WorkflowProcessingError.configurationMismatch }
    return try childURL(name: name, parent: documents.folder, in: documents.space)
  }

  private func workflowFile(
    _ url: URL, id: String?, space: CloudSpace, credential: AccessCredential
  ) async throws -> CloudItem {
    let rows = try await listing(
      url, space: space, children: false, expectedID: id, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true)
    guard rows.count == 1, let current = rows.first, !current.isFolder,
      id.map({ workflowExact(current.id, $0) }) ?? true,
      (try? Self.strongETag(current.etag)) != nil
    else { throw WorkflowProcessingError.staleReview }
    return current
  }

  private func requireWorkflowAbsence(
    _ url: URL, space: CloudSpace, credential: AccessCredential
  ) async throws {
    do {
      _ = try await listing(
        url, space: space, children: false, expectedID: nil, credential: credential,
        requireOrdinaryMetadata: true, requireExactSelf: true)
    } catch CloudError.http(404) {
      return
    }
    throw WorkflowProcessingError.staleReview
  }
}
