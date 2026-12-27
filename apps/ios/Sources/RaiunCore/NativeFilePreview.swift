import Foundation

/// The preview carries display data only. It never resolves links or exposes a form's publication.
public enum NativeFilePreview: Sendable {
  case archive([ArchiveMember])
  case form(FormPreview)
  case drawing(ExcalidrawScene)

  public static func supports(_ item: CloudItem, in space: CloudSpace) -> Bool {
    guard space.isPersonal == true || space.isProject == true,
      let size = item.size, size > 0,
      !item.url.pathComponents.contains(where: { $0.lowercased().hasSuffix(".vault") }),
      (try? OrdinaryFileCopyReader.validateSource(item)) != nil
    else { return false }
    switch item.url.pathExtension.lowercased() {
    case "zip", "tar", "tgz", "gz": return size <= Int64(ArchiveCatalog.maximumBytes)
    case "ocform": return size <= Int64(FormPreview.maximumBytes)
    case "drawio": return size <= Int64(DrawioScene.maximumBytes)
    case "excalidraw": return size <= Int64(ExcalidrawScene.maximumBytes)
    default: return false
    }
  }

  public static func supportsArchive(_ item: CloudItem, in space: CloudSpace) -> Bool {
    switch item.url.pathExtension.lowercased() {
    case "zip", "tar", "tgz", "gz":
      return supports(item, in: space)
    default:
      return false
    }
  }

  static func decode(_ bytes: Data, for item: CloudItem) throws -> Self {
    let suffix = item.url.pathExtension.lowercased()
    switch suffix {
    case "zip", "tar", "tgz", "gz":
      return .archive(try ArchiveCatalog.read(bytes, extension: suffix, fileName: item.name))
    case "ocform": return .form(try FormPreview.read(bytes))
    case "drawio": return .drawing(try DrawioScene.read(bytes))
    case "excalidraw": return .drawing(try ExcalidrawScene.read(bytes))
    default: throw CloudError.invalidName
    }
  }
}
