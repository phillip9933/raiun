import Foundation

/// A bounded current-folder review. Final identity and transport checks remain mandatory.
public enum OrdinaryFileBatchDownloadPolicy {
  public static let maximumCount = 20
  public static func validate(_ items: [CloudItem], folder: URL) throws {
    guard (1...maximumCount).contains(items.count) else { throw CloudError.invalidResponse }
    var ids: Set<Data> = []
    var urls: Set<Data> = []
    let parent = Data(folder.appendingPathComponent("", isDirectory: true).absoluteString.utf8)
    for item in items {
      guard !item.isFolder, !item.isEncryptedBoundary, let size = item.size, size >= 0,
        !item.id.isEmpty, ids.insert(Data(item.id.utf8)).inserted,
        urls.insert(Data(item.url.absoluteString.utf8)).inserted,
        Data(
          item.url.deletingLastPathComponent().appendingPathComponent("", isDirectory: true)
            .absoluteString.utf8) == parent
      else { throw CloudError.invalidResponse }
      _ = try OpenCloudClient.strongETag(item.etag)
    }
  }

}
