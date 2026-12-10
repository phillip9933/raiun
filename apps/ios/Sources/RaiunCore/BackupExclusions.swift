import Foundation

public enum BackupPlanningError: Error, Equatable, Sendable {
  case invalidRules, invalidRelativePath, invalidDateTemplate, unsupportedDate,
    matchingLimitExceeded
}

/// Android-compatible case-sensitive UTF-16 glob rules. This performs no traversal.
public struct BackupExclusions: Sendable {
  private enum Token: Sendable {
    case unit(UInt16)
    case star, globstar, globstarDirectory
  }
  private struct Rule: Sendable {
    let tokens: [Token]
    let basename: Bool
    let directoryOnly: Bool
  }
  private let rules: [Rule]

  /// Normalizes line endings and removes only lines that match Android's blank-line rule.
  /// Nonblank pattern contents are preserved exactly for editor round-trips.
  public static func patternLines(_ patterns: String) -> [String] {
    patterns.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
      .filter { !$0.utf16.allSatisfy(Self.whitespace) }
  }

  public init(patterns: String) throws {
    guard patterns.utf16.count <= 8_192 else { throw BackupPlanningError.invalidRules }
    let lines = Self.patternLines(patterns)
    guard lines.count <= 100 else { throw BackupPlanningError.invalidRules }
    rules = try lines.map { line in
      guard line.utf16.count <= 255, !line.hasPrefix("/"),
        !line.utf16.contains(where: { $0 == 92 || $0 < 32 || (127...159).contains($0) })
      else { throw BackupPlanningError.invalidRules }
      let directoryOnly = line.hasSuffix("/")
      let body = directoryOnly ? String(line.dropLast()) : line
      let parts = body.split(separator: "/", omittingEmptySubsequences: false)
      guard !body.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
        throw BackupPlanningError.invalidRules
      }
      return Rule(
        tokens: Self.tokenize(body), basename: !body.contains("/"), directoryOnly: directoryOnly)
    }
  }

  /// Invalid/over-complex input throws; it never silently becomes an included file.
  /// Unlike Android's normalizing matcher, paths must already be strictly relative.
  public func excludes(relativePath: String, isDirectory: Bool) throws -> Bool {
    let parts = try BackupPathGrammar.segments(
      relativePath, displayRoot: false, componentLimit: 4_096, allowVaultName: true)
    var remainingWork = 2_000_000
    var prefix: [UInt16] = []
    for (index, part) in parts.enumerated() {
      if index > 0 { prefix.append(47) }
      let name = Array(part.utf16)
      prefix.append(contentsOf: name)
      let directory = index < parts.count - 1 || isDirectory
      for rule in rules where !rule.directoryOnly || directory {
        let target = rule.basename ? name : prefix
        let work = rule.tokens.count * (target.count + 1)
        guard work <= remainingWork else { throw BackupPlanningError.matchingLimitExceeded }
        remainingWork -= work
        if Self.matches(rule.tokens, target) { return true }
      }
    }
    return false
  }

  private static func tokenize(_ value: String) -> [Token] {
    let units = Array(value.utf16)
    var result: [Token] = []
    var index = 0
    while index < units.count {
      if units[index] == 42 {
        if index + 1 < units.count, units[index + 1] == 42 {
          if index + 2 < units.count, units[index + 2] == 47 {
            result.append(.globstarDirectory)
            index += 3
          } else {
            result.append(.globstar)
            index += 2
          }
        } else {
          result.append(.star)
          index += 1
        }
      } else {
        result.append(.unit(units[index]))
        index += 1
      }
    }
    return result
  }

  private static func matches(_ tokens: [Token], _ path: [UInt16]) -> Bool {
    var suffix = [Bool](repeating: false, count: path.count + 1)
    suffix[path.count] = true
    for token in tokens.reversed() {
      var result = [Bool](repeating: false, count: path.count + 1)
      switch token {
      case .star, .globstar:
        for at in stride(from: path.count, through: 0, by: -1) {
          let crossesSlash: Bool
          if case .globstar = token { crossesSlash = true } else { crossesSlash = false }
          result[at] =
            suffix[at]
            || (at < path.count && (crossesSlash || path[at] != 47) && result[at + 1])
        }
      case .globstarDirectory:
        var slashCompletion = false
        for at in stride(from: path.count, through: 0, by: -1) {
          if at < path.count, path[at] == 47, suffix[at + 1] { slashCompletion = true }
          result[at] = suffix[at] || slashCompletion
        }
      case .unit(let unit):
        for at in path.indices {
          result[at] = (unit == 63 ? path[at] != 47 : unit == path[at]) && suffix[at + 1]
        }
      }
      suffix = result
    }
    return suffix[0]
  }

  // Kotlin Char.isWhitespace, including space separators and Java's extra whitespace controls.
  private static func whitespace(_ unit: UInt16) -> Bool {
    (9...13).contains(unit) || (28...32).contains(unit) || unit == 160 || unit == 5_760
      || (8_192...8_202).contains(unit) || unit == 8_232 || unit == 8_233 || unit == 8_239
      || unit == 8_287 || unit == 12_288
  }
}

enum BackupPathGrammar {
  static func segments(
    _ value: String, displayRoot: Bool, componentLimit: Int = 255, allowVaultName: Bool = false
  ) throws -> [String] {
    guard value.utf16.count <= 4_160, !value.contains("//") else {
      throw BackupPlanningError.invalidRelativePath
    }
    var path = value
    if displayRoot {
      if path.hasPrefix("/") { path.removeFirst() }
      if path.hasSuffix("/") { path.removeLast() }
    }
    if path.isEmpty { return [] }
    let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard parts.count <= 64, parts.reduce(0, { $0 + $1.utf16.count }) <= 4_096 else {
      throw BackupPlanningError.invalidRelativePath
    }
    for part in parts {
      guard part.utf16.count <= componentLimit else {
        throw BackupPlanningError.invalidRelativePath
      }
      do { try EndpointPolicy.validateName(part) } catch CloudError.vaultUnsupported {
        guard allowVaultName else { throw BackupPlanningError.invalidRelativePath }
      } catch { throw BackupPlanningError.invalidRelativePath }
    }
    return parts
  }
}
