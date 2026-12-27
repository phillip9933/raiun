import Foundation

/// Limits on a single companion path component. The client revalidates the complete destination.
enum WorkflowDocumentPresentation {
  static func isValidFilename(_ name: String) -> Bool {
    let forbidden = CharacterSet.controlCharacters.union(
      CharacterSet(charactersIn: "/\\:?*<>|\"#%"))
    return (5...150).contains(name.utf16.count) && name.lowercased().hasSuffix(".pdf")
      && name.utf8.count <= 255 && name.trimmingCharacters(in: .whitespacesAndNewlines) == name
      && name.utf8.elementsEqual(name.precomposedStringWithCanonicalMapping.utf8)
      && name.rangeOfCharacter(from: forbidden) == nil
  }

  /// Page large OCR blocks without cutting UTF-8 scalars or grapheme clusters.
  static func sections(of text: String) -> [Substring] {
    var parts = [Substring]()
    var remaining = text[...]
    while !remaining.isEmpty {
      let end =
        remaining.index(remaining.startIndex, offsetBy: 2048, limitedBy: remaining.endIndex)
        ?? remaining.endIndex
      parts.append(remaining[..<end])
      remaining = remaining[end...]
    }
    return parts
  }
}
