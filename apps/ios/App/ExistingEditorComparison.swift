import Foundation

enum ExistingEditorComparison {
  struct Line: Equatable {
    enum Change: Equatable { case inserted, removed }
    let change: Change
    let number: Int
    let text: String
  }

  struct Result: Equatable {
    let lines: [Line]
    let limited: Bool
  }

  /// Drop shared edges before diffing. The full versions remain available even
  /// when the changed region is too large for a responsive inline comparison.
  static func compare(cloud: String, draft: String) -> Result {
    let original = lines(cloud)
    let edited = lines(draft)
    let prefix = zip(original, edited).prefix { $0.0 == $0.1 }.count
    let oldTail = original.dropFirst(prefix)
    let newTail = edited.dropFirst(prefix)
    let suffix = zip(oldTail.reversed(), newTail.reversed()).prefix { $0.0 == $0.1 }.count
    let oldMiddle = oldTail.dropLast(suffix)
    let newMiddle = newTail.dropLast(suffix)
    guard oldMiddle.count <= 300, newMiddle.count <= 300 else {
      return Result(lines: [], limited: true)
    }
    let changes = Array(newMiddle).difference(from: Array(oldMiddle))
    return Result(
      lines: changes.map { change in
        switch change {
        case .remove(let offset, let line, _):
          Line(
            change: .removed, number: prefix + offset + 1,
            text: String(decoding: line, as: UTF8.self))
        case .insert(let offset, let line, _):
          Line(
            change: .inserted, number: prefix + offset + 1,
            text: String(decoding: line, as: UTF8.self))
        }
      }.sorted {
        ($0.change == .inserted ? 1 : 0, $0.number) < ($1.change == .inserted ? 1 : 0, $1.number)
      },
      limited: false)
  }

  private static func lines(_ source: String) -> [Data] {
    var result: [Data] = []
    var line = Data()
    for character in source {
      if character.isNewline {
        // Include the separator so mixed and changed line endings remain distinguishable.
        line.append(contentsOf: String(character).utf8)
        result.append(line)
        line = Data()
      } else {
        line.append(contentsOf: String(character).utf8)
      }
    }
    result.append(line)
    return result
  }
}
