import Foundation

/// A manual cloud recovery stays separate from the original sync history.
struct FolderSyncCloudRecoveryReceipt: Codable, Sendable {
  let path: FolderSyncPath
  let original: String
  let digest: String
  let baseID: String
  let baseETag: String
  let destination: String
  var verified: Version?

  struct Version: Codable, Sendable {
    let resourceID: String
    let etag: String
    let size: Int64

    func matches(_ current: FolderSyncDecision.Remote) -> Bool {
      resourceID.utf8.elementsEqual(current.resourceID.utf8)
        && etag.utf8.elementsEqual(current.etag.utf8) && size == current.size
    }
  }

  func matches(
    path: FolderSyncPath, name: String, baseline: FolderSyncDecision.Baseline
  ) -> Bool {
    self.path == path && original.utf8.elementsEqual(name.utf8)
      && digest == baseline.local.sha256
      && baseID.utf8.elementsEqual(baseline.remote.resourceID.utf8)
      && baseETag.utf8.elementsEqual(baseline.remote.etag.utf8)
  }

  func validate() throws {
    guard FolderSyncReview.validLocalEditName(original),
      FolderSyncDecision.Local(sha256: digest) != nil,
      FolderSyncDecision.Remote(resourceID: baseID, etag: baseETag) != nil
    else { throw FolderBackupProfileError.invalidProfile }
    try FolderSyncReview.validateCloudRecoveryDestination(destination)
    if let verified {
      guard
        FolderSyncDecision.Remote(
          resourceID: verified.resourceID, etag: verified.etag, size: verified.size) != nil,
        !verified.resourceID.utf8.elementsEqual(baseID.utf8)
      else { throw FolderBackupProfileError.invalidProfile }
    }
  }
}
