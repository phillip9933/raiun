import Combine
import Foundation
import RaiunCore

struct ArchiveMemberSaveCandidate: Identifiable, Sendable {
  let id = UUID()
  let member: ArchiveMember
  let name: String

  init?(_ member: ArchiveMember) {
    guard
      let name = Self.safeLeaf(path: member.path, size: member.size, isFolder: member.isFolder)
    else { return nil }
    self.member = member
    self.name = name
  }

  static func safeLeaf(path: String, size: Int64, isFolder: Bool) -> String? {
    guard !isFolder, (0...Int64(ArchiveCatalog.maximumBytes)).contains(size),
      let leaf = path.components(separatedBy: "/").last, let first = leaf.utf8.first,
      first != 46, leaf.utf8.last != 46,
      !leaf.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }),
      (try? OrdinaryFileCopyReader.validateName(leaf)) != nil,
      OCNoteExport.OrdinaryDestination.supports(leaf)
    else { return nil }
    return leaf
  }
}

extension AppStore {
  func saveArchiveMember(
    _ selection: ArchiveMemberSaveCandidate, from access: NativePreviewAccess, revision: UUID,
    to folder: URL
  ) async throws {
    let check: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard access.activeRevision(in: self) == revision else { throw CancellationError() }
    }
    try check()
    let destination = try await captureArchiveSaveDestination(folder)
    try check()
    let (item, space) = (access.target.item, access.target.space)
    let bytes = try await withNativePreviewReader(access, revision: revision) {
      reader, authorization, requireCurrent in
      try await reader.extract(
        selection.member, for: item, in: space, credential: authorization,
        expectedParentID: access.destination.folderItemID, requireCurrent: requireCurrent)
    }
    try check()
    guard Int64(bytes.count) == selection.member.size else {
      throw FileDownloadError.sizeMismatch
    }
    try await publishArchiveMember(bytes, as: selection.name, to: destination, check: check)
  }

  private func captureArchiveSaveDestination(_ folder: URL) async throws
    -> OCNoteExport.OrdinaryDestination
  {
    let worker = Task.detached(priority: .userInitiated) {
      try Task.checkCancellation()
      return try OCNoteExport.OrdinaryDestination(folder: folder)
    }
    return try await withTaskCancellationHandler {
      try await worker.value
    } onCancel: {
      worker.cancel()
    }
  }

  private func publishArchiveMember(
    _ bytes: Data, as name: String, to destination: OCNoteExport.OrdinaryDestination,
    check: @escaping @MainActor @Sendable () throws -> Void
  ) async throws {
    try check()
    let lease = BulkFilesCopyLease()
    // Source changes and scene revocation must stop the off-main provider writer.
    let owner = objectWillChange.sink { _ in lease.revoke() }
    let scene = appLock.objectWillChange.sink { _ in lease.revoke() }
    defer {
      owner.cancel()
      scene.cancel()
      lease.revoke()
    }
    try await networkMutation(
      {
        try await check()
        let worker = Task.detached(priority: .userInitiated) {
          try destination.save(bytes, name: name, requireCurrent: lease.requireCurrent)
        }
        try await withTaskCancellationHandler {
          try await worker.value
        } onCancel: {
          lease.revoke()
          worker.cancel()
        }
      }, onRetired: { _ in OCNoteExportError.publishUncertain })
    do {
      try check()
      try lease.requireCurrent()
    } catch {
      throw OCNoteExportError.publishUncertain
    }
  }
}
