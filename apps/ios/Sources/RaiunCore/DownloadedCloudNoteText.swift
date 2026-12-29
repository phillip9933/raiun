import Foundation

/// A read-only view of visible note text for local search. No renderer is opened.
public enum DownloadedCloudNoteText {
  public enum Failure: Error { case unsupportedDocument }

  private static let maximumNodeDepth = 32
  private static let fields: Set<String> = ["type", "text", "content", "marks", "attrs"]
  private static let blocks: Set<String> = [
    "doc", "paragraph", "heading", "blockquote", "codeBlock", "bulletList", "orderedList",
    "listItem", "taskList", "taskItem", "table", "tableRow", "tableCell", "tableHeader",
  ]
  private static let separators: Set<String> = ["image", "horizontalRule", "hardBreak"]

  public static func searchableText(_ bytes: Data) throws -> String {
    try Task.checkCancellation()
    if bytes.isEmpty { return "" }
    _ = try VersionedCloudNote.decode(bytes)
    // Each nested note node adds an object and a content array. Allow a few
    // more containers for inert mark or node attributes.
    try BoundedJSONKeys.validate(
      bytes, maximumDepth: 2 * maximumNodeDepth + 6, maximumContainers: 16_384)
    guard let document = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
    else { throw Failure.unsupportedDocument }
    var text = ""
    try appendText(document, depth: 0, to: &text)
    return text
  }

  private static func appendText(
    _ node: [String: Any], depth: Int, to text: inout String
  ) throws {
    try Task.checkCancellation()
    guard depth <= maximumNodeDepth, node.keys.allSatisfy(fields.contains),
      let type = node["type"] as? String, (depth == 0) == (type == "doc")
    else { throw Failure.unsupportedDocument }
    if type == "text" {
      guard node["content"] == nil, let value = node["text"] as? String
      else { throw Failure.unsupportedDocument }
      try TextEditorDocument.validateText(value)
      text.append(value)
      return
    }
    guard node["text"] == nil,
      blocks.contains(type) || (separators.contains(type) && node["content"] == nil)
    else { throw Failure.unsupportedDocument }
    if let value = node["content"] {
      guard let children = value as? [[String: Any]] else { throw Failure.unsupportedDocument }
      for child in children { try appendText(child, depth: depth + 1, to: &text) }
    }
    text.append("\n")
  }
}
