import Foundation

public enum PublicFormsError: Error, Equatable, Sendable {
  case invalidLink, unavailable, invalidForm, unsupportedForm, invalidAnswers
  case changed, rejected, uncertain
}

public struct PublicFormOption: Identifiable, Equatable, Sendable {
  public let id: String
  public let label: String
}

public struct PublicFormField: Identifiable, Equatable, Sendable {
  public enum Kind: String, Equatable, Sendable {
    case text, textarea, number, email, url, radio, checkbox, select, boolean, date, time

    var textLimit: Int? {
      switch self {
      case .text: return 1_000
      case .textarea: return 20_000
      case .email: return 320
      case .url: return 2_048
      case .date: return 10
      case .time: return 5
      default: return nil
      }
    }

    var usesOptions: Bool { self == .radio || self == .checkbox || self == .select }
  }

  public let id: String
  public let label: String
  public let description: String
  public let type: Kind
  public let required: Bool
  public let options: [PublicFormOption]
  public let minLength: Int?
  public let maxLength: Int?
  public let min: Double?
  public let max: Double?
  public let maxChoices: Int?
}

/// A response form loaded through a single admitted public link.
public struct PublicForm: CustomDebugStringConvertible, Sendable {
  public let title: String
  public let description: String
  public let fields: [PublicFormField]
  public let revision: String
  let source: PublicFormLink
  public var debugDescription: String { "PublicForm(redacted)" }

  @discardableResult
  public func validate(_ answers: [String: PublicFormAnswer]) throws -> [String: PublicFormAnswer] {
    let answers = try validatedAnswers(answers)
    // A UUID has a fixed encoded length, so review can enforce the exact request budget.
    _ = try PublicFormSubmissionBody(
      revision: revision, submissionId: "00000000-0000-0000-0000-000000000000", answers: answers
    ).encoded()
    return answers
  }

  func matches(_ fresh: Self) -> Bool {
    source == fresh.source && revision == fresh.revision
      && title.utf8.elementsEqual(fresh.title.utf8)
      && description.utf8.elementsEqual(fresh.description.utf8)
      && fields.elementsEqual(fresh.fields) { left, right in
        left == right && left.label.utf8.elementsEqual(right.label.utf8)
          && left.description.utf8.elementsEqual(right.description.utf8)
          && left.options.elementsEqual(right.options) {
            $0.label.utf8.elementsEqual($1.label.utf8)
          }
      }
  }
}
