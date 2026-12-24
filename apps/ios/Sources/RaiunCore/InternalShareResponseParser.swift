import Foundation

enum InternalShareResponseParser {
  static let maximumBytes = 64 * 1_024
  static let rejectionStatuses: Set<Int> = [400, 401, 403, 404, 405, 409, 412, 422]

  static func created(
    _ response: HTTPResponse, item: CloudItem, recipient: ShareRecipient, permissions: Int,
    requireOrdinaryUser: Bool = false
  ) throws -> InternalShareAcknowledgement {
    let root = try object(response)
    let row = try singleGrant(
      root, response: response, item: item, requireMatchingSources: requireOrdinaryUser)
    if requireOrdinaryUser, row.kind != .user || !row.hasOrdinaryRecipient {
      throw CloudError.invalidResponse
    }
    guard row.kind == (recipient.kind == .user ? .user : .group),
      let returnedRecipient = row.recipientID,
      InternalSharePolicy.equal(returnedRecipient, recipient.id),
      row.permissions == .recognizedBits(permissions)
    else { throw CloudError.invalidResponse }
    return InternalShareAcknowledgement(shareID: row.id)
  }

  static func updated(
    _ response: HTTPResponse, grant: ItemShareRow, item: CloudItem, permissions: Int
  ) throws -> InternalShareAcknowledgement {
    let root = try object(response)
    let row = try singleGrant(root, response: response, item: item, confirmingUpdate: true)
    guard row.hasOrdinaryRecipient, InternalSharePolicy.sameGrantIdentity(grant, row),
      row.permissions == .recognizedBits(permissions)
    else { throw CloudError.invalidResponse }
    return InternalShareAcknowledgement(shareID: row.id)
  }

  static func revoked(_ response: HTTPResponse, grant: ItemShareRow, resourceID: String) throws
    -> InternalShareAcknowledgement
  {
    let root = try object(response)
    try validateRevokedData(root, response: response, grant: grant, resourceID: resourceID)
    return InternalShareAcknowledgement(shareID: grant.id)
  }

  private static func validateRevokedData(
    _ root: [String: Any], response: HTTPResponse, grant: ItemShareRow, resourceID: String
  ) throws {
    guard grant.kind == .user || grant.kind == .group,
      let ocs = root["ocs"] as? [String: Any], let data = ocs["data"]
    else {
      throw CloudError.invalidResponse
    }
    if data is [Any] {
      let rows = try ItemSharingParser.rows(response, resourceID: resourceID)
      guard rows.isEmpty else { throw CloudError.invalidResponse }
      return
    }
    // Reva clears the deleted grant's ID before returning its former fields.
    guard var value = data as? [String: Any], (value["id"] as? String) == ""
    else { throw CloudError.invalidResponse }

    for key in ["item_source", "file_source"] where value[key] != nil && !(value[key] is NSNull) {
      guard let source = try ItemSharingParser.text(value[key]),
        InternalSharePolicy.equal(source, resourceID)
      else {
        throw CloudError.invalidResponse
      }
    }

    value["id"] = grant.id
    var converted = root
    var convertedOCS = ocs
    convertedOCS["data"] = [value]
    converted["ocs"] = convertedOCS
    let normalized = HTTPResponse(
      status: response.status, body: try JSONSerialization.data(withJSONObject: converted))
    let rows = try ItemSharingParser.rows(normalized, resourceID: resourceID)
    guard rows.count == 1, let row = rows.first,
      InternalSharePolicy.sameGrantIdentity(grant, row),
      value["permissions"] == nil || value["permissions"] is NSNull
        || row.permissions == grant.permissions
    else { throw CloudError.invalidResponse }
  }

  private static func singleGrant(
    _ root: [String: Any], response: HTTPResponse, item: CloudItem,
    confirmingUpdate: Bool = false, requireMatchingSources: Bool = false
  ) throws -> ItemShareRow {
    try envelope(root, response: response)
    guard var ocs = root["ocs"] as? [String: Any], let value = ocs["data"] as? [String: Any]
    else { throw CloudError.invalidResponse }
    if confirmingUpdate {
      if let meta = ocs["meta"] as? [String: Any], let status = meta["status"],
        (status as? String) != "ok"
      {
        throw CloudError.invalidResponse
      }
      // Reva returns matching item_source and file_source aliases. Conflicting
      // identifiers cannot confirm which resource was changed.
      for key in ["item_source", "file_source"] {
        if let raw = value[key], !(raw is NSNull) {
          guard let resource = try ItemSharingParser.text(raw),
            InternalSharePolicy.equal(resource, item.id)
          else { throw CloudError.invalidResponse }
        }
      }
    }
    ocs["data"] = [value]
    var converted = root
    converted["ocs"] = ocs
    let rows = try ItemSharingParser.rows(
      HTTPResponse(
        status: response.status, body: JSONSerialization.data(withJSONObject: converted)),
      resourceID: item.id, requireMatchingSources: requireMatchingSources)
    guard rows.count == 1, let row = rows.first else { throw CloudError.invalidResponse }
    try InternalSharePolicy.managed(row, item: item)
    return row
  }

  private static func envelope(_ root: [String: Any], response: HTTPResponse) throws {
    guard var ocs = root["ocs"] as? [String: Any], var meta = ocs["meta"] as? [String: Any]
    else { throw CloudError.invalidResponse }
    // Check OCS status/continuation before the action-specific data shape. Keep
    // original totalitems for validation against the actual created row below.
    meta.removeValue(forKey: "totalitems")
    ocs["meta"] = meta
    ocs["data"] = []
    var converted = root
    converted["ocs"] = ocs
    _ = try ItemSharingParser.rows(
      HTTPResponse(
        status: response.status, body: JSONSerialization.data(withJSONObject: converted)),
      resourceID: "")
  }

  private static func object(_ response: HTTPResponse) throws -> [String: Any] {
    try Task.checkCancellation()
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    guard response.status == 200 else {
      if rejectionStatuses.contains(response.status) {
        throw InternalShareError.serverRejected(response.status)
      }
      throw CloudError.http(response.status)
    }
    do {
      guard let root = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
      else { throw CloudError.invalidResponse }
      return root
    } catch { throw CloudError.invalidResponse }
  }
}
