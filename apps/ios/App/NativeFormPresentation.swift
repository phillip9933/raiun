import Foundation
import RaiunCore

enum NativeFormPresentation {
  static func searchInput(_ value: String) -> String {
    String(value.unicodeScalars.prefix(256))
  }

  static func visibleIndices(in form: FormPreview, query: String, requiredOnly: Bool) -> [Int] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    func matches(_ value: String) -> Bool {
      value.range(of: needle, options: .caseInsensitive) != nil
    }
    return form.fields.indices.filter { index in
      let field = form.fields[index]
      return (!requiredOnly || field.required)
        && (needle.isEmpty || matches(field.label) || matches(field.description)
          || field.options.contains(where: matches))
    }
  }

  static func answerTypeLabel(_ type: String) -> String? {
    switch type {
    case "text": "Short text"
    case "textarea": "Long text"
    case "number": "Number"
    case "email": "Email address"
    case "url": "Web address"
    case "radio": "Single choice"
    case "checkbox": "Multiple selections"
    case "select": "Dropdown"
    case "boolean": "Yes or no"
    case "date": "Date"
    case "time": "Time"
    case "file": "File upload"
    default: nil
    }
  }
}
