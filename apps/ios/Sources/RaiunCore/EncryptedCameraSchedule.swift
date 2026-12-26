import Foundation

/// Remember an explicit approval, never a handle to a key or an access credential.
/// Every component must come from a complete, fresh listing under the unlocked root.
public struct EncryptedCameraSchedule: Codable, Equatable, Sendable {
  public let consentID: UUID
  private let version: Int
  private let path: [Data]

  init(route: [EncryptedDirectory], proof: Data, destination: Data) throws {
    guard !proof.isEmpty, (2...EncryptedSpaceDirectoryClient.maximumDepth).contains(route.count)
    else { throw EncryptedCameraBackupPlan.Failure.invalidSelection }
    for (index, directory) in route.enumerated() {
      guard directory.lineage.count == index + 1,
        directory.scope.hasSameIdentity(as: route[0].scope),
        index == 0 || directory.lineage.dropLast().elementsEqual(route[index - 1].lineage)
      else { throw EncryptedCameraBackupPlan.Failure.changedSelection }
    }
    version = 1
    consentID = UUID()
    path = route.map { EncryptedOfflineFileIdentity.directoryFingerprint($0, proof: proof) }
    guard valid(for: destination) else { throw EncryptedCameraBackupPlan.Failure.changedSelection }
  }

  func valid(for destination: Data) -> Bool {
    version == 1 && (2...EncryptedSpaceDirectoryClient.maximumDepth).contains(path.count)
      && path.allSatisfy { $0.count == 32 } && Set(path).count == path.count
      && path.last == destination
  }

  public func matches(root: EncryptedDirectory, proof: Data) -> Bool {
    !proof.isEmpty && root.lineage.count == 1
      && path.first == EncryptedOfflineFileIdentity.directoryFingerprint(root, proof: proof)
  }

  public func resolve(
    root: EncryptedDirectory, proof: Data,
    folders: @Sendable (EncryptedDirectory) async throws -> [EncryptedDirectory]
  ) async throws -> [EncryptedDirectory] {
    guard matches(root: root, proof: proof) else {
      throw EncryptedCameraBackupPlan.Failure.changedSelection
    }
    var route = [root]
    var current = root
    for fingerprint in path.dropFirst() {
      try Task.checkCancellation()
      let children = try await folders(current)
      try Task.checkCancellation()
      let matches = children.filter {
        EncryptedOfflineFileIdentity.directoryFingerprint($0, proof: proof) == fingerprint
      }
      guard matches.count == 1, let child = matches.first,
        child.lineage.dropLast().elementsEqual(current.lineage),
        child.scope.hasSameIdentity(as: root.scope)
      else { throw EncryptedCameraBackupPlan.Failure.changedSelection }
      route.append(child)
      current = child
    }
    return route
  }
}
