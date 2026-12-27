import Foundation

public enum PublicFormAnswer: CustomStringConvertible, CustomDebugStringConvertible, Encodable,
  Equatable, Sendable
{
  case text(String)
  case number(Double)
  case boolean(Bool)
  case choice(String)
  case choices([String])

  public var description: String { "PublicFormAnswer(redacted)" }
  public var debugDescription: String { description }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .text(let value), .choice(let value): try container.encode(value)
    case .number(let value): try container.encode(value)
    case .boolean(let value): try container.encode(value)
    case .choices(let values): try container.encode(values)
    }
  }
}

extension PublicForm {
  func validatedAnswers(_ input: [String: PublicFormAnswer]) throws -> [String: PublicFormAnswer] {
    guard input.count <= fields.count else { throw PublicFormsError.invalidAnswers }
    var pending = input
    var answers: [String: PublicFormAnswer] = [:]
    for field in fields {
      if let answer = try field.validate(pending.removeValue(forKey: field.id)) {
        answers[field.id] = answer
      }
    }
    guard pending.isEmpty else { throw PublicFormsError.invalidAnswers }
    return answers
  }
}

extension PublicFormField {
  fileprivate func validate(_ answer: PublicFormAnswer?) throws -> PublicFormAnswer? {
    guard let answer else { return try missing() }
    switch (type, answer) {
    case (.text, .text(let value)), (.textarea, .text(let value)), (.email, .text(let value)),
      (.url, .text(let value)), (.date, .text(let value)), (.time, .text(let value)):
      if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return try missing() }
      try validateText(value)
    case (.number, .number(let value)):
      guard value.isFinite, value >= (min ?? -.infinity), value <= (max ?? .infinity)
      else { throw PublicFormsError.invalidAnswers }
    case (.boolean, .boolean):
      break
    case (.select, .choice(let id)), (.radio, .choice(let id)):
      if id.isEmpty { return try missing() }
      guard options.contains(where: { $0.id == id }) else { throw PublicFormsError.invalidAnswers }
    case (.checkbox, .choices(let ids)):
      if ids.isEmpty { return try missing() }
      let allowed = Set(options.map(\.id))
      guard ids.count <= (maxChoices ?? allowed.count), ids.count <= allowed.count,
        Set(ids).count == ids.count, ids.allSatisfy(allowed.contains)
      else { throw PublicFormsError.invalidAnswers }
    default:
      throw PublicFormsError.invalidAnswers
    }
    return answer
  }

  private func missing() throws -> PublicFormAnswer? {
    guard !required else { throw PublicFormsError.invalidAnswers }
    return nil
  }

  private func validateText(_ value: String) throws {
    let length = value.utf16.count
    guard length >= (minLength ?? 0), length <= (maxLength ?? Int.max),
      length <= (type.textLimit ?? 0),
      PublicFormDecoder.isSafeText(value, multiline: type == .textarea)
    else { throw PublicFormsError.invalidAnswers }
    let valid: Bool
    switch type {
    case .email:
      let parts = value.split(separator: "@", omittingEmptySubsequences: false)
      valid =
        parts.count == 2 && !parts[0].isEmpty
        && parts[1].split(separator: ".", omittingEmptySubsequences: false).count >= 2
        && parts[1].split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
          !$0.isEmpty
        }
        && !value.unicodeScalars.contains {
          CharacterSet.whitespacesAndNewlines.contains($0)
            || CharacterSet.controlCharacters.contains($0)
        }
    case .url:
      let parts = URLComponents(string: value)
      valid =
        (parts?.scheme?.lowercased() == "https" || parts?.scheme?.lowercased() == "http")
        && parts?.host?.isEmpty == false && parts?.url != nil && parts?.string == value
    case .date:
      valid = validDate(value)
    case .time:
      let parts = value.split(separator: ":", omittingEmptySubsequences: false)
      valid =
        parts.count == 2
        && Self.digits(parts[0], count: 2).map { $0 < 24 } == true
        && Self.digits(parts[1], count: 2).map { $0 < 60 } == true
    default:
      valid = true
    }
    guard valid else { throw PublicFormsError.invalidAnswers }
  }

  private func validDate(_ value: String) -> Bool {
    let parts = value.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3, let year = Self.digits(parts[0], count: 4), year > 0,
      let month = Self.digits(parts[1], count: 2), (1...12).contains(month),
      let day = Self.digits(parts[2], count: 2), day > 0
    else { return false }
    let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
    return day <= [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
  }

  private static func digits(_ value: Substring, count: Int) -> Int? {
    guard value.utf8.count == count, value.utf8.allSatisfy({ (48...57).contains($0) })
    else { return nil }
    return Int(value)
  }
}
