import CoreFoundation
import Foundation

public struct FormPreviewField: Equatable, Sendable {
  public let label: String
  public let description: String
  public let type: String
  public let required: Bool
  public let options: [String]
}

public enum FormPreviewError: Error, Equatable {
  case invalidForm
}

/// A description of the form only. This model has no submission or link information.
public struct FormPreview: Equatable, Sendable {
  public let title: String
  public let description: String
  public let fields: [FormPreviewField]

  public static let maximumBytes = 2 * 1_024 * 1_024
  private static let maximumFields = 256
  private static let maximumOptionsPerField = 200
  private static let maximumOptionsTotal = 2_048
  private static let maximumLabelBytes = 512
  private static let maximumDescriptionBytes = 8_192
  private static let maximumIDBytes = 128
  private static let fieldTypes: Set<String> = [
    "text", "textarea", "number", "email", "url", "radio", "checkbox",
    "select", "boolean", "date", "time", "file",
  ]

  public static func read(_ bytes: Data) throws -> FormPreview {
    guard (1...maximumBytes).contains(bytes.count) else { throw FormPreviewError.invalidForm }
    try checkJSONCapacity(bytes)
    guard String(data: bytes, encoding: .utf8) != nil,
      let root = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
      let version = root["schemaVersion"] as? NSNumber,
      CFGetTypeID(version) != CFBooleanGetTypeID(), version.doubleValue == 1,
      let source = root["fields"] as? [Any], source.count <= maximumFields
    else { throw FormPreviewError.invalidForm }
    var seenFields: Set<String> = []
    var fields: [FormPreviewField] = []
    var optionCount = 0
    for raw in source {
      guard let field = raw as? [String: Any], try seenFields.insert(id(field["id"])).inserted
      else {
        throw FormPreviewError.invalidForm
      }
      let archived = try boolean(field["archived"] ?? false)
      if !archived {
        let preview = try fieldPreview(field)
        optionCount += preview.options.count
        guard optionCount <= maximumOptionsTotal else { throw FormPreviewError.invalidForm }
        fields.append(preview)
      }
    }
    return FormPreview(
      title: try text(root["title"], limit: maximumLabelBytes),
      description: try text(root["description"], limit: maximumDescriptionBytes), fields: fields)
  }

  private static func fieldPreview(_ field: [String: Any]) throws -> FormPreviewField {
    let type = try text(field["type"], limit: 16)
    guard fieldTypes.contains(type) else { throw FormPreviewError.invalidForm }
    let options = try field["options"].map(options) ?? []
    return FormPreviewField(
      label: try text(field["label"], limit: maximumLabelBytes),
      description: try text(field["description"], limit: maximumDescriptionBytes),
      type: type, required: try boolean(field["required"]), options: options)
  }

  private static func options(_ raw: Any) throws -> [String] {
    guard let list = raw as? [Any], list.count <= maximumOptionsPerField else {
      throw FormPreviewError.invalidForm
    }
    var seen: Set<String> = []
    return try list.map {
      guard let option = $0 as? [String: Any], try seen.insert(id(option["id"])).inserted else {
        throw FormPreviewError.invalidForm
      }
      return try text(option["label"], limit: maximumLabelBytes)
    }
  }

  private static func id(_ raw: Any?) throws -> String {
    let value = try text(raw, limit: maximumIDBytes)
    guard value.contains(where: { !$0.isWhitespace }),
      value.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control })
    else { throw FormPreviewError.invalidForm }
    return value
  }

  private static func boolean(_ raw: Any?) throws -> Bool {
    guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
      throw FormPreviewError.invalidForm
    }
    return value.boolValue
  }

  private static func text(_ raw: Any?, limit: Int) throws -> String {
    guard let value = raw as? String, value.utf8.count <= limit else {
      throw FormPreviewError.invalidForm
    }
    return value
  }

  // Count only delimiters outside strings, before the recursive decoder examines the JSON.
  static func checkJSONCapacity(_ bytes: Data) throws {
    var depth = 0
    var count = 0
    var quoted = false
    var escaped = false
    for byte in bytes {
      if quoted {
        if escaped {
          escaped = false
        } else if byte == 92 {
          escaped = true
        } else if byte == 34 {
          quoted = false
        }
      } else {
        switch byte {
        case 34: quoted = true
        case 123, 91:
          depth += 1
          count += 1
          guard depth <= 12, count <= 4_096 else { throw FormPreviewError.invalidForm }
        case 125, 93:
          depth -= 1
          guard depth >= 0 else { throw FormPreviewError.invalidForm }
        default: break
        }
      }
    }
    guard depth == 0, !quoted else { throw FormPreviewError.invalidForm }
  }
}
