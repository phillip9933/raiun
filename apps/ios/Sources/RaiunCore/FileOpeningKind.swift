import Foundation

/// File types with an Android file-opening preference equivalent.
public enum FileOpeningKind: Sendable, Equatable {
  case text
  case pdf
  case image

  public static func classify(filename: String) -> Self? {
    let suffix = (filename as NSString).pathExtension.lowercased()
    return switch suffix {
    case "pdf": .pdf
    case "jpg", "jpeg", "png", "webp", "gif", "bmp", "heic", "heif": .image
    default: TextEditorDocument.supportsTextExtension(suffix) ? .text : nil
    }
  }
}
