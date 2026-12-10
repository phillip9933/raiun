import Foundation

/// Matches Android's provider-declared MIME-family filters. Filename extensions
/// and file contents never substitute for missing provider type metadata.
public enum FolderBackupMediaType: String, Codable, CaseIterable, Sendable {
  case photos = "IMAGE"
  case videos = "VIDEO"
  case allFiles = "ALL"

  public func includes(contentType: String?) -> Bool {
    switch self {
    case .allFiles: true
    case .photos: contentType?.hasPrefix("image/") == true
    case .videos: contentType?.hasPrefix("video/") == true
    }
  }
}
