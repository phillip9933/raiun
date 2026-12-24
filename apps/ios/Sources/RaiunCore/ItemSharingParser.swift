import CoreFoundation
import Foundation

enum ItemSharingParser {
  static let maximumRows = 10_000

  static func capabilities(_ response: HTTPResponse) throws -> ItemSharingCapabilities {
    let ocs = try envelope(response, maximumBytes: ItemSharingClient.maximumCapabilityBytes)
    guard let data = ocs["data"] as? [String: Any],
      let capabilities = data["capabilities"] as? [String: Any]
    else { throw CloudError.invalidResponse }
    let sharing = try object(capabilities, "files_sharing") ?? [:]
    let enabled: Bool
    if sharing["api_enabled"] != nil {
      enabled = try boolean(sharing, "api_enabled")
    } else {
      enabled = try legacyAPI(sharing["api"])
    }
    let links = try object(sharing, "public") ?? [:]
    let publicEnabled = try boolean(links, links["enabled"] != nil ? "enabled" : "api_enabled")
    let password = try object(links, "password")
    let expiration = try object(links, "expire_date") ?? [:]
    let days: Int?
    if let raw = expiration["days"], !(raw is NSNull) {
      guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
        throw CloudError.invalidResponse
      }
      days = try integer(number, maximum: Int(Int32.max))
    } else {
      days = nil
    }
    // Unlike the older sharing fields, malformed guest advertisement disables
    // only guest support. It cannot prevent ordinary sharing inspection.
    let guest = sharing["guest_links"] as? [String: Any]
    let guestEnabled = guest.flatMap { exactBoolean($0["enabled"]) } ?? false
    try Task.checkCancellation()
    return ItemSharingCapabilities(
      sharingEnabled: enabled, publicLinksEnabled: enabled && publicEnabled,
      guestInvitationsEnabled: enabled && guestEnabled,
      publicLinkPasswordSupported: password != nil,
      publicLinkPasswordEnforced: try boolean(password ?? [:], "enforced"),
      publicLinkExpirationSupported: try boolean(expiration, "enabled"),
      publicLinkExpirationEnforced: try boolean(expiration, "enforced"),
      publicLinkExpirationDays: days.flatMap { $0 > 0 ? $0 : nil })
  }

  static func rows(
    _ response: HTTPResponse, resourceID: String, requireMatchingSources: Bool = false
  ) throws -> [ItemShareRow] {
    try shareRows(response) { row, id, kind in
      let itemSource = try text(row["item_source"])
      let fileSource: String?
      if requireMatchingSources || itemSource == nil {
        fileSource = try text(row["file_source"])
      } else {
        fileSource = nil
      }
      if requireMatchingSources, let itemSource, let fileSource,
        !itemSource.utf8.elementsEqual(fileSource.utf8)
      {
        throw CloudError.invalidResponse
      }
      let source = itemSource ?? fileSource
      let association: ItemShareAssociation
      if let source {
        association =
          source.utf8.elementsEqual(resourceID.utf8) ? .inspectedResource : .otherResource
      } else {
        association = .unspecified
      }
      let permissions: ItemSharePermissions
      if let bits = try optionalInteger(row["permissions"], maximum: Int32.max) {
        permissions = bits & ~31 == 0 ? .recognizedBits(bits) : .unsupportedBits(bits)
      } else {
        permissions = .unspecified
      }
      let itemType = try text(row["item_type"])
      return ItemShareRow(
        id: id, kind: kind, resourceID: source, association: association,
        path: try text(row["path"]), recipientID: try text(row["share_with"]),
        displayName: try text(row["share_with_displayname"]),
        additionalInfo: try text(row["share_with_additional_info"]), permissions: permissions,
        label: try text(row["name"]), expiration: try text(row["expiration"], maximum: 128),
        isFolder: itemType == "folder" ? true : itemType == "file" ? false : nil,
        hasOrdinaryRecipient: hasOrdinaryRecipient(row["share_with_user_type"], kind: kind))
    }
  }

  static func inventoryRows(
    _ response: HTTPResponse, accountID: String, server: URL
  ) throws -> [AccountShareInventoryRow] {
    try shareRows(response) { row, shareID, kind in
      let secretValues = ["url", "token", "password", "link"].compactMap { row[$0] as? String }
        .filter { !$0.isEmpty }
      func displayText(_ field: String, maximum: Int = 4_096) -> String? {
        guard let value = try? text(row[field], maximum: maximum),
          !value.contains("://"),
          !secretValues.contains(where: { value.contains($0) })
        else { return nil }
        return value
      }
      return AccountShareInventoryRow(
        id: UUID(), kind: kind, path: displayText("path"),
        recipientName: kind == .user || kind == .group
          ? displayText("share_with_displayname") : nil,
        label: kind == .publicLink ? displayText("name") : nil,
        expiration: displayText("expiration", maximum: 128),
        wireShareID: Data(shareID.utf8),
        exactIdentity: inventoryIdentity(
          row, shareID: shareID, kind: kind, accountID: accountID, server: server),
        verifiedPermissions: inventoryPermissions(row["permissions"]))
    }
  }

  private static func inventoryIdentity(
    _ row: [String: Any], shareID: String, kind: ItemShareKind, accountID: String, server: URL
  ) -> AccountShareInventoryIdentity? {
    guard kind == .user || kind == .group || kind == .publicLink,
      let shareID = exactIdentifier(shareID), let accountID = exactIdentifier(accountID),
      let itemSource = optionalExactIdentifier(row["item_source"]),
      let fileSource = optionalExactIdentifier(row["file_source"]),
      let resourceID = itemSource ?? fileSource,
      itemSource == nil || fileSource == nil || itemSource == fileSource,
      let server = exactIdentifier(server.absoluteString)
    else { return nil }
    let recipientID = optionalExactIdentifier(row["share_with"]).flatMap { $0 }
    let ordinaryRecipient = hasOrdinaryRecipient(row["share_with_user_type"], kind: kind)
    let isFolder: Bool?
    switch try? text(row["item_type"]) {
    case "folder": isFolder = true
    case "file": isFolder = false
    default: isFolder = nil
    }
    return AccountShareInventoryIdentity(
      accountID: Data(accountID.utf8), server: Data(server.utf8), shareID: Data(shareID.utf8),
      resourceID: resourceID, kind: kind,
      recipientID: kind == .user || kind == .group ? recipientID : nil,
      ordinaryRecipient: ordinaryRecipient, isFolder: isFolder)
  }

  private static func optionalExactIdentifier(_ value: Any?) -> Data?? {
    guard let value, !(value is NSNull) else { return .some(nil) }
    guard let identifier = exactIdentifier(value) else { return nil }
    return .some(Data(identifier.utf8))
  }

  private static func exactIdentifier(_ value: Any?) -> String? {
    guard let identifier = try? text(value, required: true),
      !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    return identifier
  }

  private static func inventoryPermissions(_ value: Any?) -> ItemSharePermissions {
    guard let bits = try? optionalInteger(value, maximum: Int32.max) else {
      return .unspecified
    }
    return bits & ~31 == 0 ? .recognizedBits(bits) : .unsupportedBits(bits)
  }

  private static func shareRows<Row>(
    _ response: HTTPResponse, decode: ([String: Any], String, ItemShareKind) throws -> Row
  ) throws -> [Row] {
    let ocs = try envelope(response, maximumBytes: ItemSharingClient.maximumShareBytes)
    guard let values = ocs["data"] as? [Any], values.count <= maximumRows else {
      throw CloudError.invalidResponse
    }
    if let meta = ocs["meta"] as? [String: Any], let total = meta["totalitems"],
      !(total is NSNull), (total as? String) != ""
    {
      guard try integer(total, maximum: maximumRows) == values.count else {
        throw CloudError.invalidResponse
      }
    }
    var identifiers = Set<Data>()
    let rows = try values.map { value in
      try Task.checkCancellation()
      guard let row = value as? [String: Any], let id = try text(row["id"], required: true),
        identifiers.insert(Data(id.utf8)).inserted,
        let type = try optionalInteger(row["share_type"], maximum: Int32.max)
      else { throw CloudError.invalidResponse }
      let kind: ItemShareKind
      switch type {
      case 0: kind = .user
      case 1: kind = .group
      case 3: kind = .publicLink
      default: kind = .unsupported(type)
      }
      return try decode(row, id, kind)
    }
    try Task.checkCancellation()
    return rows
  }

  static func envelope(_ response: HTTPResponse, maximumBytes: Int) throws -> [String: Any] {
    try Task.checkCancellation()
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    // Inspection and capability decisions require a complete response. A ranged
    // subset must not confirm grant absence or silently change feature policy.
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    let root: [String: Any]
    do {
      guard let object = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
      else { throw CloudError.invalidResponse }
      root = object
    } catch {
      throw CloudError.invalidResponse
    }
    guard let ocs = root["ocs"] as? [String: Any], let meta = ocs["meta"] as? [String: Any],
      let rawStatus = meta["statuscode"]
    else { throw CloudError.invalidResponse }
    let status = try integer(rawStatus, maximum: 9_999)
    guard [100, 200].contains(status) else { throw ItemSharingError.ocs(status) }
    // No paging contract is implemented. Explicit continuation must not become
    // a silently complete empty or partial list.
    for container in [root, ocs, meta] {
      for key in ["@odata.nextLink", "nextLink", "next"] {
        if let value = container[key], !(value is NSNull) {
          guard let text = value as? String, text.isEmpty else { throw CloudError.invalidResponse }
        }
      }
    }
    return ocs
  }

  private static func object(_ parent: [String: Any], _ key: String) throws -> [String: Any]? {
    guard let value = parent[key] else { return nil }
    guard let object = value as? [String: Any] else { throw CloudError.invalidResponse }
    return object
  }

  private static func exactBoolean(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
      return nil
    }
    return number.boolValue
  }

  private static func boolean(_ object: [String: Any], _ key: String) throws -> Bool {
    guard let value = object[key] else { return false }
    guard let boolean = exactBoolean(value) else { throw CloudError.invalidResponse }
    return boolean
  }

  private static func legacyAPI(_ value: Any?) throws -> Bool {
    guard let value else { return false }
    if let boolean = exactBoolean(value) { return boolean }
    if let object = value as? [String: Any] {
      return try boolean(object, object["enabled"] != nil ? "enabled" : "api_enabled")
    }
    // Numeric/string lookalikes cannot enable a Boolean capability.
    throw CloudError.invalidResponse
  }

  private static func optionalInteger(_ value: Any?, maximum: Int32) throws -> Int? {
    guard let value, !(value is NSNull) else { return nil }
    return try integer(value, maximum: Int(maximum))
  }

  private static func hasOrdinaryRecipient(_ subtype: Any?, kind: ItemShareKind) -> Bool {
    guard kind == .user || kind == .group else { return false }
    guard let subtype else { return kind == .group }
    return (try? optionalInteger(subtype, maximum: Int32.max)) == 0
  }

  private static func integer(_ value: Any, maximum: Int) throws -> Int {
    let source: String
    if let text = value as? String {
      source = text
    } else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
      source = number.stringValue
    } else {
      throw CloudError.invalidResponse
    }
    guard !source.isEmpty, source.utf8.count <= 20,
      source.utf8.allSatisfy({ (48...57).contains($0) }),
      let result = Int(source), result <= maximum
    else { throw CloudError.invalidResponse }
    return result
  }

  static func text(_ value: Any?, required: Bool = false, maximum: Int = 4_096) throws
    -> String?
  {
    guard let value, !(value is NSNull) else {
      guard !required else { throw CloudError.invalidResponse }
      return nil
    }
    let text: String
    if let string = value as? String {
      text = string
    } else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
      let string = number.stringValue
      guard !string.isEmpty, string.utf8.allSatisfy({ (48...57).contains($0) }) else {
        throw CloudError.invalidResponse
      }
      text = string
    } else {
      throw CloudError.invalidResponse
    }
    guard text.utf8.count <= maximum,
      !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidResponse }
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      guard !required else { throw CloudError.invalidResponse }
      return nil
    }
    return text
  }
}
