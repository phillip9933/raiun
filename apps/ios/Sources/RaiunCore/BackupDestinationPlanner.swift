import Foundation

/// Validated relative names only; this is not a destination URL, permission or upload request.
public struct BackupPlannedFile: Sendable {
  public let parentSegments: [String]
  public let filename: String
  public let usesUndatedFolder: Bool
  public var relativeSegments: [String] { parentSegments + [filename] }
}

public enum BackupDestinationPlanner {
  /// Timezone is required; planning never reads the device's current locale, timezone or clock.
  public static func plan(
    destinationPath: String, relativeParent: String, filename: String,
    dateOrganization: String = "NONE", epochMilliseconds: Int64?, timeZone: TimeZone
  ) throws -> BackupPlannedFile {
    let destination = try BackupPathGrammar.segments(destinationPath, displayRoot: true)
    let source = try BackupPathGrammar.segments(relativeParent, displayRoot: false)
    let names = try BackupPathGrammar.segments(filename, displayRoot: false)
    guard names.count == 1 else { throw BackupPlanningError.invalidRelativePath }
    let template: String
    switch dateOrganization {
    case "NONE": template = ""
    case "YEAR_MONTH": template = "[YYYY]/[MM]"
    default: template = dateOrganization
    }
    var dateParts: [String] = []
    var undated = false
    if !template.isEmpty {
      let pieces = try parseTemplate(template)
      if let epochMilliseconds, epochMilliseconds > 0 {
        dateParts = try format(pieces, epochMilliseconds: epochMilliseconds, timeZone: timeZone)
      } else {
        dateParts = ["Undated"]
        undated = true
      }
    } else if dateOrganization != "NONE" {
      throw BackupPlanningError.invalidDateTemplate
    }
    let parent = destination + dateParts + source
    _ = try BackupPathGrammar.segments((parent + names).joined(separator: "/"), displayRoot: false)
    return BackupPlannedFile(parentSegments: parent, filename: filename, usesUndatedFolder: undated)
  }

  private enum Piece {
    case literal(String)
    case token(String)
  }

  private static func parseTemplate(_ template: String) throws -> [Piece] {
    guard !template.isEmpty, template.utf16.count <= 128 else {
      throw BackupPlanningError.invalidDateTemplate
    }
    let components = template.split(separator: "/", omittingEmptySubsequences: false)
    guard components.count <= 16,
      components.allSatisfy({ !$0.isEmpty && $0.utf16.count <= 64 && $0 != "." && $0 != ".." })
    else { throw BackupPlanningError.invalidDateTemplate }
    let units = Array(template.utf16)
    let supported: Set<String> = ["YYYY", "YY", "MMMM", "MMM", "MM", "M", "DD", "D"]
    var pieces: [Piece] = []
    var literal: [UInt16] = []
    var index = 0
    var foundToken = false
    while index < units.count {
      if units[index] == 91 {
        guard let end = units[(index + 1)...].firstIndex(of: 93) else {
          throw BackupPlanningError.invalidDateTemplate
        }
        let token = String(decoding: units[(index + 1)..<end], as: UTF16.self)
        guard supported.contains(token) else { throw BackupPlanningError.invalidDateTemplate }
        if !literal.isEmpty { pieces.append(.literal(String(decoding: literal, as: UTF16.self))) }
        literal = []
        pieces.append(.token(token))
        foundToken = true
        index = end + 1
      } else {
        let unit = units[index]
        let allowedLiteral: Bool
        if let scalar = UnicodeScalar(unit) {
          switch scalar.properties.generalCategory {
          case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter,
            .otherLetter, .decimalNumber:
            allowedLiteral = true
          default: allowedLiteral = [32, 46, 47, 95, 45].contains(unit)
          }
        } else {
          allowedLiteral = false
        }
        guard allowedLiteral else { throw BackupPlanningError.invalidDateTemplate }
        literal.append(unit)
        index += 1
      }
    }
    guard foundToken else { throw BackupPlanningError.invalidDateTemplate }
    if !literal.isEmpty { pieces.append(.literal(String(decoding: literal, as: UTF16.self))) }
    return pieces
  }

  private static func format(
    _ pieces: [Piece], epochMilliseconds: Int64, timeZone: TimeZone
  ) throws -> [String] {
    // Java Instant supports larger years; this portable tranche deliberately bounds Gregorian output.
    guard epochMilliseconds <= 253_402_300_799_999 else {
      throw BackupPlanningError.unsupportedDate
    }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let date = Date(timeIntervalSince1970: Double(epochMilliseconds) / 1_000)
    let components = calendar.dateComponents([.era, .year, .month, .day], from: date)
    guard components.era == 1, let year = components.year, (1...9_999).contains(year),
      let month = components.month, (1...12).contains(month), let day = components.day
    else { throw BackupPlanningError.unsupportedDate }
    let months = [
      "January", "February", "March", "April", "May", "June", "July", "August", "September",
      "October", "November", "December",
    ]
    let values = [
      "YYYY": padded(year, width: 4), "YY": padded(year % 100, width: 2),
      "MMMM": months[month - 1], "MMM": String(months[month - 1].prefix(3)),
      "MM": padded(month, width: 2), "M": String(month),
      "DD": padded(day, width: 2), "D": String(day),
    ]
    let result = try pieces.map { piece -> String in
      switch piece {
      case .literal(let value): return value
      case .token(let key):
        guard let value = values[key] else { throw BackupPlanningError.invalidDateTemplate }
        return value
      }
    }.joined()
    guard result.utf16.count <= 512 else { throw BackupPlanningError.invalidDateTemplate }
    return try BackupPathGrammar.segments(result, displayRoot: false)
  }

  private static func padded(_ value: Int, width: Int) -> String {
    let text = String(value)
    return String(repeating: "0", count: max(0, width - text.count)) + text
  }
}
