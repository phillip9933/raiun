import Foundation

enum ServerNotificationsParser {
  static let maximumBytes = 2 * 1_024 * 1_024
  private static let maximumRows = 10_000

  static func parse(_ response: HTTPResponse) throws -> [ServerNotification] {
    try Task.checkCancellation()
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    if response.status == 204 {
      guard response.body.isEmpty else { throw CloudError.invalidResponse }
      return []
    }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    let envelope: Envelope
    do { envelope = try JSONDecoder().decode(Envelope.self, from: response.body) } catch {
      throw CloudError.invalidResponse
    }
    guard [100, 200].contains(envelope.ocs.meta.status) else {
      throw ServerNotificationsError.ocs(envelope.ocs.meta.status)
    }
    let standard = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions.insert(.withFractionalSeconds)
    let tokens = try NSRegularExpression(pattern: #"\{([a-zA-Z]+)\}"#)
    var ids = Set<Data>()
    let rows = try envelope.ocs.rows.map { row in
      try Task.checkCancellation()
      let id = row.notificationID.value
      guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        id.utf8.count <= 1_024,
        !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
        ids.insert(Data(id.utf8)).inserted, row.datetime.utf8.count <= 64,
        let date = fractional.date(from: row.datetime) ?? standard.date(from: row.datetime)
      else { throw CloudError.invalidResponse }
      let subject = row.subject ?? ""
      let plain = row.message ?? ""
      let rich = row.messageRich ?? ""
      try boundedText(subject)
      try boundedText(plain)
      try boundedText(rich)
      guard (row.objectType ?? "").utf8.count <= 256 else { throw CloudError.invalidResponse }
      return ServerNotification(
        id: id, subject: subject,
        message: try render(
          plain: plain, rich: rich, labels: row.parameters?.labels ?? [:], tokens: tokens),
        recordedAt: date, isShare: row.objectType == "share")
    }
    try Task.checkCancellation()
    return rows.sorted {
      $0.recordedAt == $1.recordedAt
        ? $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) : $0.recordedAt > $1.recordedAt
    }
  }

  private static func boundedText(_ text: String) throws {
    guard text.utf8.count <= 4_096,
      !text.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0) && ![9, 10, 13].contains($0.value)
      })
    else { throw CloudError.invalidResponse }
  }

  private static func render(
    plain: String, rich: String, labels: [String: String], tokens: NSRegularExpression
  ) throws -> String {
    guard !rich.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return plain }
    var output = ""
    var previous = rich.startIndex
    var unresolved = false
    let range = NSRange(rich.startIndex..<rich.endIndex, in: rich)
    for match in tokens.matches(in: rich, range: range) {
      guard let full = Range(match.range, in: rich),
        let name = Range(match.range(at: 1), in: rich)
      else { throw CloudError.invalidResponse }
      output += rich[previous..<full.lowerBound]
      if let label = labels[String(rich[name])] {
        // Labels are plain text and are never scanned again for nested substitutions.
        output += label
      } else {
        unresolved = true
        output += rich[full]
      }
      guard output.utf8.count <= 8_192 else { throw CloudError.invalidResponse }
      previous = full.upperBound
    }
    output += rich[previous...]
    guard output.utf8.count <= 8_192 else { throw CloudError.invalidResponse }
    if unresolved && !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return plain }
    return output
  }

  private struct Envelope: Decodable { let ocs: OCS }

  private struct OCS: Decodable {
    let meta: Meta
    let rows: [Row]
    enum CodingKeys: String, CodingKey { case meta, data }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      meta = try container.decode(Meta.self, forKey: .meta)
      guard container.contains(.data) else { throw CloudError.invalidResponse }
      if try container.decodeNil(forKey: .data) {
        rows = []
      } else {
        var list = try container.nestedUnkeyedContainer(forKey: .data)
        if let count = list.count, count > ServerNotificationsParser.maximumRows {
          throw CloudError.invalidResponse
        }
        var result: [Row] = []
        while !list.isAtEnd {
          guard result.count < ServerNotificationsParser.maximumRows else {
            throw CloudError.invalidResponse
          }
          result.append(try list.decode(Row.self))
        }
        rows = result
      }
    }
  }

  private struct Meta: Decodable {
    let status: Int
    enum CodingKeys: String, CodingKey { case statuscode }

    init(from decoder: any Decoder) throws {
      let value = try decoder.container(keyedBy: CodingKeys.self)
        .decode(StringOrInteger.self, forKey: .statuscode).value
      guard !value.isEmpty, value.utf8.count <= 4,
        value.utf8.allSatisfy({ (48...57).contains($0) }), let status = Int(value)
      else { throw CloudError.invalidResponse }
      self.status = status
    }
  }

  private struct StringOrInteger: Decodable {
    let value: String

    init(from decoder: any Decoder) throws {
      let container = try decoder.singleValueContainer()
      if let text = try? container.decode(String.self) {
        value = text
      } else {
        // Decode the integer directly, never through Double/NSNumber and rounding.
        value = String(try container.decode(UInt64.self))
      }
    }
  }

  private struct Row: Decodable {
    let notificationID: StringOrInteger
    let subject: String?
    let message: String?
    let messageRich: String?
    let datetime: String
    let objectType: String?
    let parameters: Parameters?
    enum CodingKeys: String, CodingKey {
      case notificationID = "notification_id"
      case subject
      case message
      case messageRich
      case datetime
      case objectType = "object_type"
      case parameters = "messageRichParameters"
    }
  }

  private struct Parameters: Decodable {
    let labels: [String: String]
    private struct Key: CodingKey {
      let stringValue: String
      var intValue: Int? { nil }
      init?(stringValue: String) { self.stringValue = stringValue }
      init?(intValue: Int) { return nil }
    }
    private enum Label: String, CodingKey { case displayname, name }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: Key.self)
      guard container.allKeys.count <= 64,
        container.allKeys.allSatisfy({ $0.stringValue.utf8.count <= 256 })
      else { throw CloudError.invalidResponse }
      var labels: [String: String] = [:]
      for (key, field) in [
        "user": Label.displayname, "resource": .name, "space": .name, "virus": .name,
      ] {
        guard let codingKey = Key(stringValue: key), container.contains(codingKey)
        else { continue }
        if try container.decodeNil(forKey: codingKey) { continue }
        let value = try container.nestedContainer(keyedBy: Label.self, forKey: codingKey)
          .decodeIfPresent(String.self, forKey: field)
        if let value {
          try ServerNotificationsParser.boundedText(value)
          if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { labels[key] = value }
        }
      }
      self.labels = labels
    }
  }
}
