import Foundation

/// A manual copy never authorizes deleting the original or participating in sync.
public enum VaultCloudCopy {
  public struct Source: Identifiable, Sendable {
    public let id = UUID()
    public let name: String
    public let version: FolderSyncDecision.Remote
    public let length: Int64
  }

  public struct Export: Identifiable, Sendable {
    public let id = UUID()
    public let original: String
    public let filename: String
    public let length: Int64

    public init(original: String, length: Int64) throws {
      guard supports(length), FolderSyncReview.validLocalEditName(original) else {
        throw CloudError.invalidName
      }
      let name = try VaultMutationName.unique(original, nonce: id, preserveExtension: true)
      guard FolderSyncReview.validLocalEditName(name) else { throw CloudError.invalidName }
      self.original = original
      self.filename = name
      self.length = length
    }
  }

  public static func supports(_ length: Int64?) -> Bool {
    guard let length else { return false }
    return length > 0 && length <= Int64(FolderSyncReview.maximumFileBytes)
  }

  /// A protected spool can return short reads. Require an exact, bounded length and EOF.
  public static func contents(length: Int64, read: (Int) throws -> Data?) throws -> Data {
    guard supports(length) else { throw CocoaError(.fileReadCorruptFile) }
    var data = Data()
    do {
      while data.count < length {
        try Task.checkCancellation()
        let count = min(64 * 1024, Int(length) - data.count)
        guard var chunk = try read(count), !chunk.isEmpty, chunk.count <= count
        else { throw CocoaError(.fileReadCorruptFile) }
        data.append(chunk)
        chunk.resetBytes(in: chunk.startIndex..<chunk.endIndex)
      }
      guard try read(1)?.isEmpty != false else { throw CocoaError(.fileReadCorruptFile) }
      return data
    } catch {
      data.resetBytes(in: data.startIndex..<data.endIndex)
      throw error
    }
  }

  public static func sources(
    _ inventory: FolderSyncReview.Inventory<FolderSyncDecision.Remote>
  ) throws -> [Source] {
    try inventory.validate()
    let names = Dictionary(grouping: inventory.entries) { FolderSyncReview.foldedName($0.name) }
    return inventory.entries.compactMap { entry in
      guard case .file(let remote) = entry.value, let size = remote.size, supports(size),
        FolderSyncReview.validLocalEditName(entry.name),
        names[FolderSyncReview.foldedName(entry.name)]?.count == 1,
        (try? VaultMutationName.unique(entry.name, nonce: UUID(), preserveExtension: true)) != nil
      else { return nil }
      return Source(name: entry.name, version: remote, length: size)
    }
  }
}
