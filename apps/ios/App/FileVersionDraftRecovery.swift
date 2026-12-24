import Foundation
import RaiunCore

enum FileVersionDraftRecovery {
  static func kind(for item: CloudItem) -> NewTextDraftKind? {
    guard (try? TextEditorDocument.validateEligibility(for: item)) != nil else { return nil }
    return kind(named: item.name)
  }

  @MainActor
  static func eligible(_ version: RemoteFileVersion, item: CloudItem) -> Bool {
    kind(named: item.name) != nil
      && version.size.map { $0 <= Int64(TextEditorDocument.maximumBytes) } == true
      && FileVersionPreviewSelection.eligible(version, item: item)
  }

  private static func kind(named filename: String) -> NewTextDraftKind? {
    switch (filename as NSString).pathExtension.lowercased() {
    case "txt": return .plainText
    case "md", "markdown": return .markdown
    default: return nil
    }
  }

  @MainActor
  static func basename(original: String, kind: NewTextDraftKind, label: String) throws -> String {
    let stem = (original as NSString).deletingPathExtension
    for candidate in ["\(stem) (\(label))", label, "\(label) 2"] {
      if (try? NewTextDraftStore.copyFilename(candidate, kind: kind, differentFrom: original))
        != nil
      {
        return candidate
      }
    }
    throw NewTextDraftError.invalidFilename
  }
}
