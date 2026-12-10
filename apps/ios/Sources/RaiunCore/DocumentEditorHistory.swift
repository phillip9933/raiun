import Foundation

/// In-memory undo and redo for the compact plain-text and Markdown editors.
public struct DocumentEditorHistory: Sendable {
  public struct Field: Equatable, Sendable {
    public let text: String
    public let selection: Range<Int>

    public init(text: String, selection: Range<Int>) {
      self.text = text
      self.selection = Self.normalized(selection, length: text.count)
    }

    private static func normalized(_ range: Range<Int>, length: Int) -> Range<Int> {
      let lower = min(max(range.lowerBound, 0), length)
      let upper = min(max(range.upperBound, lower), length)
      return lower..<upper
    }
  }

  public private(set) var field: Field
  private var undoStack: [Field] = []
  private var redoStack: [Field] = []
  private(set) var retainedUTF8Bytes = 0

  static let historyEntryLimit = 20
  static let historyByteLimit = 5 * TextEditorDocument.maximumBytes

  public var canUndo: Bool { !undoStack.isEmpty }
  public var canRedo: Bool { !redoStack.isEmpty }
  var retainedEntryCount: Int { undoStack.count + redoStack.count }

  public init(text: String = "", selection: Range<Int>? = nil) {
    let cursor = text.count
    field = Field(text: text, selection: selection ?? cursor..<cursor)
  }

  /// Record an accepted text-field change. The caller validates the text before committing it.
  public mutating func edit(
    currentText: String, currentSelection: Range<Int>, nextText: String,
    nextSelection: Range<Int>
  ) {
    synchronize(text: currentText, selection: currentSelection)
    let next = Field(text: nextText, selection: nextSelection)
    guard !next.text.utf8.elementsEqual(field.text.utf8) else {
      field = next
      return
    }
    if field.text.utf8.count <= TextEditorDocument.maximumBytes {
      undoStack.append(field)
      retainedUTF8Bytes += field.text.utf8.count
      retainedUTF8Bytes -= redoStack.reduce(0) { $0 + $1.text.utf8.count }
      redoStack.removeAll(keepingCapacity: true)
      trimHistory()
    } else {
      clearHistory()
    }
    field = next
  }

  /// Keep the active selection current without creating an undo step.
  public mutating func updateSelection(text: String, selection: Range<Int>) {
    synchronize(text: text, selection: selection)
  }

  /// External replacements start a new editing branch and cannot be undone into stale content.
  public mutating func synchronize(text: String, selection: Range<Int>) {
    let next = Field(text: text, selection: selection)
    guard next.text.utf8.elementsEqual(field.text.utf8) else {
      clearHistory()
      field = next
      return
    }
    field = next
  }

  @discardableResult
  public mutating func undo(currentText: String, currentSelection: Range<Int>) -> Field {
    synchronize(text: currentText, selection: currentSelection)
    guard let previous = undoStack.popLast() else { return field }
    retainedUTF8Bytes -= previous.text.utf8.count
    redoStack.append(field)
    retainedUTF8Bytes += field.text.utf8.count
    field = previous
    trimHistory()
    return field
  }

  @discardableResult
  public mutating func redo(currentText: String, currentSelection: Range<Int>) -> Field {
    synchronize(text: currentText, selection: currentSelection)
    guard let next = redoStack.popLast() else { return field }
    retainedUTF8Bytes -= next.text.utf8.count
    undoStack.append(field)
    retainedUTF8Bytes += field.text.utf8.count
    field = next
    trimHistory()
    return field
  }

  public mutating func reset(text: String = "", selection: Range<Int>? = nil) {
    clearHistory()
    let cursor = text.count
    field = Field(text: text, selection: selection ?? cursor..<cursor)
  }

  private mutating func clearHistory() {
    undoStack.removeAll(keepingCapacity: false)
    redoStack.removeAll(keepingCapacity: false)
    retainedUTF8Bytes = 0
  }

  private mutating func trimHistory() {
    while undoStack.count + redoStack.count > Self.historyEntryLimit
      || retainedUTF8Bytes > Self.historyByteLimit
    {
      if !undoStack.isEmpty {
        retainedUTF8Bytes -= undoStack.removeFirst().text.utf8.count
      } else if !redoStack.isEmpty {
        retainedUTF8Bytes -= redoStack.removeFirst().text.utf8.count
      } else {
        retainedUTF8Bytes = 0
        break
      }
    }
  }
}
