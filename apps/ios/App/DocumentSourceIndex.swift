import Foundation

/// Character offsets match TextSelection, including CRLF and composed characters.
struct DocumentSourceIndex {
  let source: String
  let lines: [Substring]
  let offsets: [Int]
  let words: Int
  let characters: Int

  init(_ source: String) {
    self.source = source
    lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    var starts = [0]
    var count = 0
    var inWord = false
    var length = 0
    for character in source {
      length += 1
      if character.isNewline { starts.append(length) }
      if !character.isWhitespace && !inWord { count += 1 }
      inWord = !character.isWhitespace
    }
    offsets = starts
    words = count
    characters = length
  }

  /// Literal matching avoids regular expressions and partial characters. Advance
  /// through the source once, even if the same character occurs on every line.
  func matches(_ query: String) -> [Range<Int>] {
    guard !query.isEmpty else { return [] }
    var matches: [Range<Int>] = []
    var start = source.startIndex
    var offset = 0
    while start < source.endIndex,
      let range = source.range(
        of: query, options: [.caseInsensitive], range: start..<source.endIndex),
      range.upperBound > start
    {
      let end = source.index(after: source.index(before: range.upperBound))
      guard end > start else { break }
      let before = source.distance(from: start, to: range.lowerBound)
      let next = source.distance(from: start, to: end)
      if end == range.upperBound, source.index(start, offsetBy: before) == range.lowerBound {
        matches.append((offset + before)..<(offset + next))
      }
      offset += next
      start = end
    }
    return matches
  }

  func replacing(_ range: Range<Int>, with value: String) -> (text: String, selection: Range<Int>)?
  {
    guard range.lowerBound >= 0, range.upperBound <= characters else { return nil }
    let lower = source.index(source.startIndex, offsetBy: range.lowerBound)
    let upper = source.index(lower, offsetBy: range.count)
    let result = String(source[..<lower]) + value + String(source[upper...])
    let trimmed = min(result.count, range.lowerBound)
    return (result, trimmed..<min(result.count, trimmed + value.count))
  }

  func headingIndices() -> [Int] {
    var fenced: (character: Character, count: Int)?
    return lines.indices.filter { index in
      let line = lines[index].drop(while: { $0 == " " })
      guard lines[index].count - line.count < 4, let first = line.first else { return false }
      let run = line.prefix(while: { $0 == first }).count
      let tail = line.dropFirst(run)
      if let current = fenced {
        if current.character == first && run >= current.count && tail.allSatisfy(\.isWhitespace) {
          fenced = nil
        }
      } else if (first == "`" || first == "~") && run >= 3 {
        fenced = (first, run)
      } else if first == "#" && run <= 6 && tail.first?.isWhitespace == true {
        return true
      }
      return false
    }
  }
}

/// An in-memory anchor only. Foundation reports one-based Markdown source
/// lines; TextSelection uses grapheme offsets. Never write a marker to a file.
struct MarkdownReadingPosition {
  var block: Int?
  var userScrolled = false
  private var entryBlock: Int?
  private var entrySelection: Range<Int>?

  init() {}

  init(source: String, selection: Range<Int>?, lines: [Int?]) {
    guard let selection else { return }
    let index = DocumentSourceIndex(source)
    guard selection.lowerBound >= 0, selection.upperBound <= index.characters else { return }
    entrySelection = selection
    let line = index.offsets.prefix { $0 <= selection.lowerBound }.count
    entryBlock = lines.indices.last { (lines[$0] ?? Int.max) <= line }
    block = entryBlock
  }

  func selection(in source: String, lines: [Int?]) -> Range<Int>? {
    guard userScrolled, let block, block != entryBlock, lines.indices.contains(block),
      let line = lines[block], line > 0
    else { return entrySelection }
    let starts = DocumentSourceIndex(source).offsets
    guard starts.indices.contains(line - 1) else { return entrySelection }
    let first = starts[line - 1]
    return first..<first
  }
}
