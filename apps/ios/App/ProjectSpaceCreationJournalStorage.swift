import Foundation
import RaiunCore
import UIKit

extension AccountStorage {
  /// File protection supplements the caller's app-lock and current-account admission.
  func projectSpaceCreationJournal() -> ProjectSpaceCreationJournal {
    ProjectSpaceCreationJournal(
      load: {
        let file = try protectedProjectSpaceCreationJournalURL(createDirectory: false)
        let handle: FileHandle
        do {
          handle = try FileHandle(forReadingFrom: file)
        } catch let error as CocoaError
          where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
        {
          try requireProtectedProjectSpaceCreationStorage()
          return nil
        }
        defer { try? handle.close() }
        let limit = ProjectSpaceCreationJournal.maximumStoredBytes
        var data = Data()
        while data.count <= limit {
          guard let bytes = try handle.read(upToCount: min(64 * 1_024, limit + 1 - data.count)),
            !bytes.isEmpty
          else { break }
          data.append(bytes)
        }
        try requireProtectedProjectSpaceCreationStorage()
        guard data.count <= limit else { throw ProjectSpaceCreationJournalError.invalidState }
        return data
      },
      save: { data in
        let file = try protectedProjectSpaceCreationJournalURL(createDirectory: true)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
      })
  }

  private func protectedProjectSpaceCreationJournalURL(createDirectory: Bool) throws -> URL {
    try requireProtectedProjectSpaceCreationStorage()
    let root = try directory(createIfMissing: createDirectory)
    let file = root.appendingPathComponent("project-space-creation.json")
    try requireProtectedProjectSpaceCreationStorage()
    return file
  }

  private func requireProtectedProjectSpaceCreationStorage() throws {
    guard UIApplication.shared.isProtectedDataAvailable else {
      throw LocalStorageError.unavailable
    }
  }
}
