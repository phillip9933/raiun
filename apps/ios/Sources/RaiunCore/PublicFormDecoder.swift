import CoreFoundation
import Foundation

enum PublicFormDecoder {
  private static let maximumFields = 100
  private static let maximumOptions = 200
  private static let maximumTotalOptions = 2_048
  private static let maximumLabelBytes = 512
  private static let maximumDescriptionBytes = 8_192

  static func read(_ bytes: Data, source: PublicFormLink) throws -> PublicForm {
    let root = try object(bytes, maximumBytes: FormPreview.maximumBytes)
    guard let settings = root["settings"] as? [String: Any],
      let list = root["fields"] as? [[String: Any]], (1...maximumFields).contains(list.count),
      let revision = root["revision"] as? String, revision.utf8.count == 8,
      revision.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { throw PublicFormsError.invalidForm }
    guard try boolean(settings["acceptingResponses"]) else { throw PublicFormsError.unavailable }
    let fields = try list.map(field)
    guard fields.reduce(0, { $0 + $1.options.count }) <= maximumTotalOptions,
      unique(fields.map(\.id)), uniqueLabels(fields.map(\.label))
    else { throw PublicFormsError.invalidForm }
    return PublicForm(
      title: try label(root["title"]), description: try description(root["description"]),
      fields: fields, revision: revision, source: source)
  }

  static func object(_ bytes: Data, maximumBytes: Int) throws -> [String: Any] {
    guard (1...maximumBytes).contains(bytes.count), String(data: bytes, encoding: .utf8) != nil
    else { throw PublicFormsError.invalidForm }
    do {
      try FormPreview.checkJSONCapacity(bytes)
      try PublicFormJSONKeys.validate(bytes)
      guard let result = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
        throw PublicFormsError.invalidForm
      }
      return result
    } catch { throw PublicFormsError.invalidForm }
  }

  static func boolean(_ raw: Any?) throws -> Bool {
    guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
      throw PublicFormsError.invalidForm
    }
    return value.boolValue
  }

  private static func field(_ raw: [String: Any]) throws -> PublicFormField {
    guard try !boolean(raw["archived"] ?? false), let value = raw["type"] as? String,
      let kind = PublicFormField.Kind(rawValue: value)
    else { throw PublicFormsError.unsupportedForm }
    let options = try raw["options"].map(optionList) ?? []
    guard kind.usesOptions == !options.isEmpty else { throw PublicFormsError.invalidForm }
    let minLength = try raw["minLength"].map(nonnegativeInteger)
    let maxLength = try raw["maxLength"].map(nonnegativeInteger)
    let min = try raw["min"].map(number)
    let max = try raw["max"].map(number)
    let maxChoices = try raw["maxChoices"].map(nonnegativeInteger)
    guard (minLength ?? 0) <= (maxLength ?? Int.max),
      (minLength ?? 0) <= (kind.textLimit ?? 0),
      minLength == nil && maxLength == nil || kind.textLimit != nil,
      (min ?? -.infinity) <= (max ?? .infinity),
      min == nil && max == nil || kind == .number,
      maxChoices == nil || kind == .checkbox
    else { throw PublicFormsError.invalidForm }
    return PublicFormField(
      id: try id(raw["id"]), label: try label(raw["label"]),
      description: try description(raw["description"]), type: kind,
      required: try boolean(raw["required"]), options: options,
      minLength: minLength, maxLength: maxLength, min: min, max: max, maxChoices: maxChoices)
  }

  private static func optionList(_ raw: Any) throws -> [PublicFormOption] {
    guard let list = raw as? [[String: Any]], list.count <= maximumOptions else {
      throw PublicFormsError.invalidForm
    }
    let options = try list.map { try PublicFormOption(id: id($0["id"]), label: label($0["label"])) }
    guard unique(options.map(\.id)), uniqueLabels(options.map(\.label)) else {
      throw PublicFormsError.invalidForm
    }
    return options
  }

  private static func id(_ raw: Any?) throws -> String {
    guard let value = raw as? String, (1...128).contains(value.utf8.count),
      value.utf8.allSatisfy(PublicFormLink.base64URLByte),
      !["__proto__", "prototype", "constructor"].contains(value.lowercased())
    else { throw PublicFormsError.invalidForm }
    return value
  }

  private static func label(_ raw: Any?) throws -> String {
    let value = try text(raw, limit: maximumLabelBytes, multiline: false)
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw PublicFormsError.invalidForm
    }
    return value
  }

  private static func description(_ raw: Any?) throws -> String {
    try text(raw, limit: maximumDescriptionBytes, multiline: true)
  }

  private static func text(_ raw: Any?, limit: Int, multiline: Bool) throws -> String {
    guard let value = raw as? String, value.utf8.count <= limit,
      isSafeText(value, multiline: multiline)
    else { throw PublicFormsError.invalidForm }
    return value
  }

  private static func number(_ raw: Any) throws -> Double {
    guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
      value.doubleValue.isFinite
    else { throw PublicFormsError.invalidForm }
    return value.doubleValue
  }

  private static func nonnegativeInteger(_ raw: Any) throws -> Int {
    let value = try number(raw)
    guard (0...Double(Int32.max)).contains(value), let integer = Int(exactly: value) else {
      throw PublicFormsError.invalidForm
    }
    return integer
  }

  private static func unique(_ values: [String]) -> Bool {
    Set(values).count == values.count
  }

  private static func uniqueLabels(_ values: [String]) -> Bool {
    unique(values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
  }

  static func isSafeText(_ value: String, multiline: Bool) -> Bool {
    value.unicodeScalars.allSatisfy { scalar in
      if multiline && (scalar == "\n" || scalar == "\r" || scalar == "\t") { return true }
      return scalar.properties.generalCategory != .control
        && scalar.properties.generalCategory != .format
    }
  }
}
