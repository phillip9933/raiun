import Foundation

enum QuickNoteName {
  /// Read a bounded first paragraph from a validated editor snapshot. Never
  /// pass the serialized note, attributes or attachment labels to the title.
  static func fromNote(_ data: Data) -> String? {
    guard data.count <= 256 * 1024,
      let document = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      document["type"] as? String == "doc", let blocks = document["content"] as? [[String: Any]]
    else { return nil }
    for block in blocks.prefix(12) {
      guard let type = block["type"] as? String, type == "paragraph" || type == "heading",
        let runs = block["content"] as? [[String: Any]]
      else { continue }
      var line = ""
      for run in runs.prefix(48) {
        guard run["type"] as? String == "text", let text = run["text"] as? String else { break }
        line.append(contentsOf: text.prefix(120))
        if line.utf8.count >= 256 { break }
      }
      if let title = suggestion(line) { return title }
    }
    return nil
  }

  /// Only propose a name. Never silently turn private text into a public file name.
  static func suggestion(_ text: String) -> String? {
    let excluded = CharacterSet.controlCharacters.union(.illegalCharacters)
      .union(CharacterSet(charactersIn: "\\/:*?\"<>|"))
    let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".#-*> "))
    for line in text.prefix(2048).split(whereSeparator: \.isNewline) {
      let value = String(line).components(separatedBy: excluded).joined(separator: " ")
        .trimmingCharacters(in: trim)
      var short = ""
      for character in value.prefix(60) {
        guard short.utf8.count + character.utf8.count <= 120 else { break }
        short.append(character)
      }
      let result = short.trimmingCharacters(in: trim)
      if !result.isEmpty { return result }
    }
    return nil
  }
}
