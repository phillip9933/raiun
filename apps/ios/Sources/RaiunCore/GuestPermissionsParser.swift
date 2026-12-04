import Foundation

enum GuestPermissionsParser {
  static let maximumBytes = 2 * 1_024 * 1_024

  static func parse(_ response: HTTPResponse) throws -> (
    guests: [GuestPermission], roles: [GuestRole]
  ) {
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    try checkNesting(response.body)
    do {
      guard let root = try JSONSerialization.jsonObject(with: response.body) as? [String: Any],
        root["@odata.nextLink"] == nil,
        root["@odata.deltaLink"] == nil,
        let roleRows = root["@libre.graph.permissions.roles.allowedValues"] as? [[String: Any]],
        roleRows.count <= 64
      else { throw CloudError.invalidResponse }
      let roles = try roleRows.map { row -> GuestRole in
        guard let id = row["id"] as? String, id.utf8.count == 36,
          id.range(
            of: "^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$",
            options: .regularExpression) != nil,
          let name = row["displayName"] as? String, validText(name, maximum: 256)
        else { throw CloudError.invalidResponse }
        return GuestRole(id: id, name: name)
      }
      guard Set(roles.map(\.key)).count == roles.count else { throw CloudError.invalidResponse }
      let rows: [[String: Any]]
      if let value = root["value"] {
        guard let collection = value as? [[String: Any]], collection.count <= 1_000 else {
          throw CloudError.invalidResponse
        }
        rows = collection
      } else {
        // The server omits value for an empty permission collection. Role metadata is mandatory.
        rows = []
      }
      let allowed = Set(roles.map(\.key))
      let guests = try rows.compactMap { try guest($0, allowed: allowed) }
      guard Set(guests.map(\.key)).count == guests.count else { throw CloudError.invalidResponse }
      return (guests, roles)
    } catch let error as CloudError { throw error } catch { throw CloudError.invalidResponse }
  }

  private static func guest(_ row: [String: Any], allowed: Set<Data>) throws -> GuestPermission? {
    guard row["link"] == nil, let recipient = row["grantedToV2"] as? [String: Any],
      recipient["group"] == nil, let user = recipient["user"] as? [String: Any],
      let type = user["@libre.graph.userType"] as? String,
      type.utf8.elementsEqual("Guest".utf8)
    else { return nil }
    guard let id = row["id"] as? String,
      let email = user["id"] as? String, validEmail(email),
      let roles = row["roles"] as? [String], !roles.isEmpty, roles.count <= 64,
      Set(roles.map { Data($0.utf8) }).count == roles.count,
      roles.allSatisfy({ allowed.contains(Data($0.utf8)) })
    else { throw CloudError.invalidResponse }
    do { _ = try GuestPermissionsEndpoint.segment(id) } catch { throw CloudError.invalidResponse }
    let expiry: String?
    if let value = row["expirationDateTime"], !(value is NSNull) {
      guard let text = value as? String, validExpiry(text) else { throw CloudError.invalidResponse }
      expiry = text
    } else {
      expiry = nil
    }
    return GuestPermission(id: id, email: email, roles: roles, expirationDateTime: expiry)
  }

  private static func validText(_ text: String, maximum: Int) -> Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf16.count <= maximum
      && !text.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.union(.newlines).contains($0)
      })
  }

  private static func validEmail(_ value: String) -> Bool {
    let local = value.split(separator: "@", omittingEmptySubsequences: false).first ?? ""
    return validText(value, maximum: 254) && value.utf8.count <= 254
      && local.utf8.count <= 64 && !value.hasPrefix(".")
      && !local.hasSuffix(".") && !value.contains("..")
      && value.range(
        of: "^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$",
        options: .regularExpression) != nil
  }

  private static func validExpiry(_ value: String) -> Bool {
    guard validText(value, maximum: 64), value.utf8.count <= 64,
      value.range(
        of:
          "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})$",
        options: .regularExpression) != nil
    else { return false }
    let date = value.prefix(10).split(separator: "-").compactMap { Int($0) }
    let time = value.dropFirst(11).prefix(8).split(separator: ":").compactMap { Int($0) }
    guard date.count == 3, time.count == 3, (1...12).contains(date[1]),
      (0...23).contains(time[0]), (0...59).contains(time[1]), (0...59).contains(time[2])
    else { return false }
    let leap =
      date[0].isMultiple(of: 4)
      && (!date[0].isMultiple(of: 100) || date[0].isMultiple(of: 400))
    let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
    guard (1...days[date[1] - 1]).contains(date[2]) else { return false }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: value) != nil || ISO8601DateFormatter().date(from: value) != nil
  }

  // Refuse pathological unknown metadata before Foundation allocates its JSON tree.
  private static func checkNesting(_ body: Data) throws {
    var quoted = false
    var escaped = false
    var depth = 0
    var containers = 0
    for byte in body {
      if quoted {
        if escaped {
          escaped = false
        } else if byte == 92 {
          escaped = true
        } else if byte == 34 {
          quoted = false
        }
      } else if byte == 34 {
        quoted = true
      } else if byte == 123 || byte == 91 {
        depth += 1
        containers += 1
        guard depth <= 32, containers <= 20_000 else { throw CloudError.invalidResponse }
      } else if byte == 125 || byte == 93 {
        depth -= 1
        guard depth >= 0 else { throw CloudError.invalidResponse }
      }
    }
  }
}
