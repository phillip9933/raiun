import Foundation
import RaiunCore

struct FolderBackupHealth: Equatable {
  enum Phase: Equatable {
    case working, preparing, uploading
    case sending(FileUploadProgress)
    case confirming
  }

  let profileID: UUID
  let accountID: String
  let reviewedCount: Int
  private(set) var processedCount = 0
  private(set) var transferID: String?

  mutating func skippedFile() {
    guard transferID == nil, processedCount < reviewedCount else { return }
    processedCount += 1
  }

  mutating func beginFile(transferID: String) {
    self.transferID = transferID
  }

  mutating func finishFile(transferID: String) {
    guard self.transferID == transferID else { return }
    processedCount += 1
    self.transferID = nil
  }

  func matches(profileID: UUID, accountID: String) -> Bool {
    self.profileID == profileID && self.accountID.utf8.elementsEqual(accountID.utf8)
  }

  func phase(entry: TransferEntry?, progress: FileUploadProgress?) -> Phase {
    guard let transferID, let entry, entry.id == transferID,
      entry.accountID.utf8.elementsEqual(accountID.utf8), entry.transferDirection == .upload
    else { return .working }
    switch entry.status {
    case .preparing: return .preparing
    case .uploading:
      guard let progress, progress.total == entry.totalBytes, progress.total > 0,
        progress.sent >= 0, progress.sent <= progress.total
      else { return .uploading }
      return progress.sent == progress.total ? .confirming : .sending(progress)
    default: return .working
    }
  }
}
