import Foundation
import RaiunCore
import SwiftUI
import UIKit

enum PublicFormDraftValue {
  case text(String)
  case boolean(Bool)
  case choice(String)
  case choices(Set<String>)

  func answer(for field: PublicFormField, locale: Locale) throws -> PublicFormAnswer? {
    switch self {
    case .text(let value):
      if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
      if field.type == .number { return .number(try Self.number(value, locale: locale)) }
      return .text(value)
    case .boolean(let value):
      return .boolean(value)
    case .choice(let value):
      return .choice(value)
    case .choices(let values):
      if values.isEmpty { return nil }
      let matches = field.options.map(\.id).filter { values.contains($0) }
      guard matches.count == values.count else { throw PublicFormsError.invalidAnswers }
      return .choices(matches)
    }
  }

  static func number(_ text: String, locale: Locale) throws -> Double {
    let separator = locale.decimalSeparator ?? "."
    let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard separator == "." || !input.contains(".") else { throw PublicFormsError.invalidAnswers }
    let normalized = input.replacingOccurrences(of: separator, with: ".")
    // Foundation's localized number parser can accept a valid prefix and ignore the rest.
    guard normalized.utf8.allSatisfy({ (48...57).contains($0) || [43, 45, 46].contains($0) }),
      let value = Double(normalized), value.isFinite
    else { throw PublicFormsError.invalidAnswers }
    return value
  }
}

struct PublicFormQuestionView: View {
  let field: PublicFormField
  @Binding var draft: PublicFormDraftValue?
  @Binding var tooLong: Bool

  var body: some View {
    Section {
      if !field.description.isEmpty {
        Text(verbatim: field.description).foregroundStyle(.secondary)
      }
      if field.required { Text("Required").font(.caption).foregroundStyle(.secondary) }
      input
      if tooLong {
        Text("This answer is too long.")
        Button("Clear answer") {
          draft = nil
          tooLong = false
        }
      }
    } header: {
      Text(verbatim: field.label)
    }
  }

  @ViewBuilder
  private var input: some View {
    switch field.type {
    case .boolean:
      Picker("Answer", selection: boolean) {
        Text("Unanswered").tag(Bool?.none)
        Text("Yes").tag(Bool?.some(true))
        Text("No").tag(Bool?.some(false))
      }
    case .radio, .select:
      Picker("Answer", selection: choice) {
        Text("Unanswered").tag(String?.none)
        ForEach(field.options, id: \.id) { option in
          Text(verbatim: option.label).tag(String?.some(option.id))
        }
      }
    case .checkbox:
      ForEach(field.options, id: \.id) { option in
        Toggle(isOn: checked(option.id)) { Text(verbatim: option.label) }
      }
    case .textarea:
      TextField("Answer", text: text, axis: .vertical)
        .lineLimit(3...8)
        .accessibilityLabel(Text(verbatim: field.label))
    case .text:
      TextField("Answer", text: text)
        .accessibilityLabel(Text(verbatim: field.label))
    case .number, .email, .url, .date, .time:
      TextField(prompt, text: text)
        .keyboardType(keyboard)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .accessibilityLabel(Text(verbatim: field.label))
      if field.type == .date || field.type == .time {
        Text(prompt).font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  private var prompt: LocalizedStringKey {
    switch field.type {
    case .date: "YYYY-MM-DD"
    case .time: "HH:mm"
    default: "Answer"
    }
  }

  private var keyboard: UIKeyboardType {
    switch field.type {
    case .email: .emailAddress
    case .url: .URL
    default: .numbersAndPunctuation
    }
  }

  private var textLimit: Int {
    switch field.type {
    case .textarea: 20_000
    case .email: 320
    case .url: 2_048
    case .date: 10
    case .time: 5
    case .number: 128
    default: 1_000
    }
  }

  private var text: Binding<String> {
    Binding {
      if case .text(let value) = draft { return value }
      return ""
    } set: { value in
      tooLong = value.utf16.count > min(textLimit, field.maxLength ?? textLimit)
      if !tooLong { draft = value.isEmpty ? nil : .text(value) }
    }
  }

  private var boolean: Binding<Bool?> {
    Binding {
      if case .boolean(let value) = draft { return value }
      return nil
    } set: {
      draft = $0.map(PublicFormDraftValue.boolean)
    }
  }

  private var choice: Binding<String?> {
    Binding {
      if case .choice(let value) = draft { return value }
      return nil
    } set: {
      draft = $0.map(PublicFormDraftValue.choice)
    }
  }

  private var selected: Set<String> {
    if case .choices(let values) = draft { return values }
    return []
  }

  private func checked(_ id: String) -> Binding<Bool> {
    Binding {
      selected.contains(id)
    } set: { included in
      var updated = selected
      if included { updated.insert(id) } else { updated.remove(id) }
      draft = updated.isEmpty ? nil : .choices(updated)
    }
  }
}

struct PublicFormAnswerValue: View {
  let answer: PublicFormAnswer
  let field: PublicFormField

  var body: some View {
    switch answer {
    case .text(let value):
      Text(verbatim: value)
    case .number(let value):
      Text(verbatim: String(value))
    case .boolean(let value):
      Text(value ? "Yes" : "No")
    case .choice(let id):
      if let option = field.options.first(where: { $0.id == id }) {
        Text(verbatim: option.label)
      }
    case .choices(let ids):
      ForEach(field.options.filter { ids.contains($0.id) }, id: \.id) { option in
        Text(verbatim: option.label)
      }
    }
  }
}
