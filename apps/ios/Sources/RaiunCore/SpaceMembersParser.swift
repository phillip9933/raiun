import CoreFoundation
import Foundation

enum SpaceMembersParser {
  enum RawDescription: Equatable {
    case missing
    case value(String)

    var text: String { if case .value(let value) = self { value } else { "" } }
  }

  struct RawQuota: Equatable {
    let total: Int64
    let used: Int64
  }

  static let maximumBytes = 2 * 1_024 * 1_024
  static let rolesKey = "@libre.graph.permissions.roles.allowedValues"
  static let actionsKey = "@libre.graph.permissions.actions.allowedValues"

  static func project(_ response: HTTPResponse, captured: CloudSpace, policy: EndpointPolicy)
    throws -> CloudSpace
  {
    let root = try object(response)
    guard let rows = root["value"] as? [[String: Any]], rows.count <= 1_000 else {
      throw CloudError.invalidResponse
    }
    var identities = Set<Data>()
    var selected: [String: Any]?
    for row in rows {
      guard let id = row["id"] as? String, validText(id, maximum: 4_096),
        identities.insert(Data(id.utf8)).inserted
      else { throw CloudError.invalidResponse }
      if id.utf8.elementsEqual(captured.id.utf8) { selected = row }
    }
    guard let row = selected else { throw CloudError.invalidResponse }
    return try projectRow(row, captured: captured, policy: policy)
  }

  private static func projectRow(
    _ row: [String: Any], captured: CloudSpace, policy: EndpointPolicy,
    vault: EncryptedSpaceMembership? = nil
  ) throws -> CloudSpace {
    guard let type = row["driveType"] as? String,
      type.utf8.elementsEqual("project".utf8),
      let name = row["name"] as? String, validText(name, maximum: 4_096),
      let resource = row["root"] as? [String: Any], resource["deleted"] == nil,
      let id = resource["id"] as? String, id.utf8.elementsEqual(captured.rootItemID.utf8),
      let rawURL = resource["webDavUrl"] as? String,
      rawURL.utf8.elementsEqual(captured.davRoot.absoluteString.utf8),
      let url = URL(string: rawURL)
    else { throw CloudError.invalidResponse }
    try policy.davRoot(url)
    if let vault {
      guard row["@libre.graph.contentType"] as? String == "application/vnd.opencloud.vault",
        vault.accepts(id: captured.id, root: id, name: name, url: url)
      else { throw CloudError.invalidResponse }
    } else if row["@libre.graph.contentType"] != nil {
      throw CloudError.invalidResponse
    }
    return CloudSpace(id: captured.id, name: name, davRoot: url, rootItemID: id, isProject: true)
  }

  /// Reads a project's raw description from one checked Graph page. Missing is distinct from
  /// an explicit empty string; malformed values never become an empty display hint.
  static func projectDescriptionIfPresent(
    _ response: HTTPResponse, captured: CloudSpace, policy: EndpointPolicy
  ) throws -> RawDescription? {
    guard let row = try projectRowIfPresent(response, captured: captured, policy: policy) else {
      return nil
    }
    guard let value = row["description"] else { return .missing }
    guard let text = value as? String, validDescription(text) else {
      throw CloudError.invalidResponse
    }
    return .value(text)
  }

  /// Reads quota counters as raw Graph integers. `used` may exceed `total` for an overused Space.
  static func projectQuotaIfPresent(
    _ response: HTTPResponse, captured: CloudSpace, policy: EndpointPolicy
  ) throws -> RawQuota? {
    guard let row = try projectRowIfPresent(response, captured: captured, policy: policy) else {
      return nil
    }
    return try rawQuota(row["quota"])
  }

  static func projectRowIfPresent(
    _ response: HTTPResponse, captured: CloudSpace, policy: EndpointPolicy,
    vault: EncryptedSpaceMembership? = nil
  ) throws -> [String: Any]? {
    let root = try object(response, allowNextLink: true)
    guard let rows = root["value"] as? [[String: Any]], rows.count <= 1_000 else {
      throw CloudError.invalidResponse
    }
    var identities = Set<Data>()
    var selected: [String: Any]?
    for row in rows {
      guard let id = row["id"] as? String, validText(id, maximum: 4_096),
        identities.insert(Data(id.utf8)).inserted
      else { throw CloudError.invalidResponse }
      if id.utf8.elementsEqual(captured.id.utf8) { selected = row }
    }
    guard let selected else { return nil }
    _ = try projectRow(selected, captured: captured, policy: policy, vault: vault)
    return selected
  }

  static func nonnegativeInteger(_ value: Any?) -> Int64? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
      return nil
    }
    let type = String(cString: number.objCType)
    guard ["c", "s", "i", "l", "q", "C", "S", "I", "L", "Q"].contains(type),
      let integer = Int64(number.stringValue), integer >= 0
    else { return nil }
    return integer
  }

  static func rawQuota(_ value: Any?) throws -> RawQuota {
    guard let quota = value as? [String: Any],
      let total = nonnegativeInteger(quota["total"]),
      let used = nonnegativeInteger(quota["used"])
    else { throw CloudError.invalidResponse }
    return RawQuota(total: total, used: used)
  }

  static func validDescription(_ value: String) -> Bool {
    value.count <= 512 && value.utf8.count <= 2_048
      && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }

  static func permissions(_ response: HTTPResponse) throws -> (
    members: [SpaceMember], roles: [SpaceMemberRole]?, actions: [String]?,
    recipientCounts: [Data: Int]?, permissionKeys: Set<Data>?
  ) {
    let root = try object(response)
    let roles: [SpaceMemberRole]?
    if let value = root[rolesKey] {
      guard let rows = value as? [[String: Any]], rows.count <= 64 else {
        throw CloudError.invalidResponse
      }
      let parsed = try rows.map { row in
        guard let id = row["id"] as? String, validText(id, maximum: 256),
          let name = row["displayName"] as? String, validText(name, maximum: 1_024)
        else { throw CloudError.invalidResponse }
        return SpaceMemberRole(id: id, name: name)
      }
      guard Set(parsed.map(\.key)).count == parsed.count else {
        throw CloudError.invalidResponse
      }
      roles = parsed
    } else {
      roles = nil
    }
    let actions: [String]?
    if let value = root[actionsKey] {
      actions = try strings(value, maximum: 256)
    } else {
      actions = nil
    }
    let rows: [[String: Any]]
    if let value = root["value"] {
      guard let collection = value as? [[String: Any]], collection.count <= 1_000 else {
        throw CloudError.invalidResponse
      }
      rows = collection
    } else {
      // v9 omits nil value. Do not turn an unrecognized empty object into a valid listing.
      guard roles != nil || actions != nil else { throw CloudError.invalidResponse }
      rows = []
    }
    let identifiers = rows.compactMap { ($0["id"] as? String).map { Data($0.utf8) } }
    guard Set(identifiers).count == identifiers.count else { throw CloudError.invalidResponse }
    let members = try rows.compactMap(member)
    let allIDsPresent = rows.allSatisfy { row in
      guard let id = row["id"] as? String else { return false }
      return validText(id, maximum: 4_096)
    }
    let permissionKeys = allIDsPresent ? Set(identifiers) : nil
    return (members, roles, actions, inviteRecipientCounts(rows), permissionKeys)
  }

  static func updatedMember(_ response: HTTPResponse) throws -> SpaceMember {
    let row = try object(response)
    guard row["value"] == nil, let member = try member(row) else {
      throw CloudError.invalidResponse
    }
    return member
  }

  static func invitedMember(_ response: HTTPResponse) throws -> SpaceMember {
    let root = try object(response)
    guard let rows = root["value"] as? [[String: Any]], rows.count == 1, let row = rows.first,
      let member = try member(row), member.hasDirectOrdinaryIdentity
    else { throw CloudError.invalidResponse }
    return member
  }

  // Preserve all observed recipient IDs, even for grants omitted from the normal member UI.
  // An opaque grant can still be shown in the read-only list but cannot prove invite absence.
  private static func inviteRecipientCounts(_ rows: [[String: Any]]) -> [Data: Int]? {
    var result = [Data: Int]()
    for row in rows {
      guard let id = row["id"] as? String, validText(id, maximum: 4_096) else { return nil }
      let sets: [[String: Any]]
      switch (row["grantedToV2"], row["grantedToIdentitiesV2"]) {
      case (let identity as [String: Any], nil):
        sets = [identity]
      case (nil, let identities as [[String: Any]]) where (1...64).contains(identities.count):
        sets = identities
      case (nil, nil)
      where row["link"] is [String: Any]
        && row["grantedTo"] == nil && row["grantedToIdentities"] == nil:
        continue
      default: return nil
      }
      for set in sets {
        guard set.count == 1, let kind = set.keys.first, kind == "user" || kind == "group",
          let identity = set[kind] as? [String: Any],
          let target = identity["id"] as? String, validText(target, maximum: 4_096)
        else { return nil }
        result[Data(target.utf8), default: 0] += 1
      }
    }
    return result
  }

  private static func member(_ row: [String: Any]) throws -> SpaceMember? {
    guard row["link"] == nil else { return nil }
    guard let recipient = row["grantedToV2"] as? [String: Any] else {
      if row["grantedToV2"] != nil { throw CloudError.invalidResponse }
      return nil
    }
    // Legacy untyped local users and explicit Member users are real user grants.
    // Guest/Federated/unknown user types never become ordinary Space members.
    let identity: [String: Any]
    let kind: SpaceMember.Kind
    let explicitOrdinaryIdentity: Bool
    if let user = recipient["user"] as? [String: Any], recipient["group"] == nil {
      if let value = user["@libre.graph.userType"] {
        guard let type = value as? String else { throw CloudError.invalidResponse }
        guard type.utf8.elementsEqual("Member".utf8) else { return nil }
      }
      explicitOrdinaryIdentity = user["@libre.graph.userType"] != nil
      identity = user
      kind = .user
    } else if let group = recipient["group"] as? [String: Any], recipient["user"] == nil {
      explicitOrdinaryIdentity = true
      identity = group
      kind = .group
    } else {
      if recipient["user"] != nil || recipient["group"] != nil {
        throw CloudError.invalidResponse
      }
      return nil
    }
    guard let id = row["id"] as? String, validText(id, maximum: 4_096),
      let identityID = identity["id"] as? String, validText(identityID, maximum: 4_096),
      let roleValues = row["roles"]
    else { throw CloudError.invalidResponse }
    let roles = try strings(roleValues, maximum: 64)
    guard !roles.isEmpty else { throw CloudError.invalidResponse }
    let name: String
    if let value = identity["displayName"] {
      guard let text = value as? String, validText(text, maximum: 4_096) else {
        throw CloudError.invalidResponse
      }
      name = text
    } else {
      name = identityID
    }
    return SpaceMember(
      id: id, identityID: identityID, name: name, kind: kind, roles: roles,
      hasDirectOrdinaryIdentity: explicitOrdinaryIdentity && row["inheritedFrom"] == nil
        && row["grantedToIdentitiesV2"] == nil,
      hasUnambiguousRemovalIdentity: explicitOrdinaryIdentity && recipient.count == 1
        && (row["inheritedFrom"] == nil || row["inheritedFrom"] is NSNull)
        && row["grantedToIdentitiesV2"] == nil && row["grantedTo"] == nil
        && row["grantedToIdentities"] == nil)
  }

  private static func strings(_ value: Any, maximum: Int) throws -> [String] {
    guard let result = value as? [String], result.count <= maximum,
      result.allSatisfy({ validText($0, maximum: 256) }),
      Set(result.map { Data($0.utf8) }).count == result.count
    else { throw CloudError.invalidResponse }
    return result
  }

  static func validText(_ value: String, maximum: Int) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && value.utf8.count <= maximum
      && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }

  private static func object(
    _ response: HTTPResponse, allowNextLink: Bool = false
  ) throws -> [String: Any] {
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    var depth = 0
    var containers = 0
    var quoted = false
    var escaped = false
    for byte in response.body {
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
    do {
      guard let root = try JSONSerialization.jsonObject(with: response.body) as? [String: Any],
        allowNextLink || root["@odata.nextLink"] == nil, root["@odata.deltaLink"] == nil
      else { throw CloudError.invalidResponse }
      return root
    } catch { throw CloudError.invalidResponse }
  }
}
