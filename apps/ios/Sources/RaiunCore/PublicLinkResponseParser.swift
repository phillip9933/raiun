import Foundation

enum PublicLinkResponseParser {
  static let maximumBytes = 64 * 1_024
  static let rejectionStatuses: Set<Int> = [400, 401, 403, 404, 405, 409, 412, 422]

  static func created(_ response: HTTPResponse, item: CloudItem) throws
    -> PublicLinkAcknowledgement
  {
    let root = try object(response, maximumBytes: maximumBytes)
    try envelope(root, response: response)
    guard var ocs = root["ocs"] as? [String: Any], let row = ocs["data"] as? [String: Any] else {
      throw CloudError.invalidResponse
    }
    ocs["data"] = [row]
    var converted = root
    converted["ocs"] = ocs
    let body = try JSONSerialization.data(withJSONObject: converted)
    let rows = try ItemSharingParser.rows(
      HTTPResponse(status: response.status, body: body), resourceID: item.id)
    guard rows.count == 1, let row = rows.first else { throw CloudError.invalidResponse }
    _ = try PublicLinkPolicy.managedRow(rows, shareID: row.id, item: item)
    guard row.permissions == .recognizedBits(1) else { throw CloudError.invalidResponse }
    return PublicLinkAcknowledgement(shareID: row.id)
  }

  static func retrieved(_ response: HTTPResponse, shareID: String, item: CloudItem) throws
    -> TransientPublicLink
  {
    let rows = try ItemSharingParser.rows(response, resourceID: item.id)
    _ = try PublicLinkPolicy.managedRow(rows, shareID: shareID, item: item)
    let root = try object(response, maximumBytes: ItemSharingClient.maximumShareBytes)
    guard let ocs = root["ocs"] as? [String: Any], let values = ocs["data"] as? [[String: Any]]
    else { throw CloudError.invalidResponse }
    // The validated parser preserves order and has already rejected duplicate IDs.
    guard let index = rows.firstIndex(where: { $0.id.utf8.elementsEqual(shareID.utf8) }),
      index < values.count, let value = values[index]["url"] as? String,
      PublicLinkPolicy.text(value, maximum: 8_192),
      let url = URL(string: value), url.absoluteString.utf8.elementsEqual(value.utf8),
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == "https", !(parts.host ?? "").isEmpty,
      parts.user == nil, parts.password == nil
    else { throw CloudError.invalidResponse }
    // A configured public host may differ from the authenticated server. This
    // value is never fetched with credentials; it is only returned explicitly.
    return TransientPublicLink(url)
  }

  static func revoked(_ response: HTTPResponse, shareID: String, resourceID: String) throws
    -> PublicLinkAcknowledgement
  {
    var root = try object(response, maximumBytes: maximumBytes)
    guard response.contentRange == nil,
      var ocs = root["ocs"] as? [String: Any], let data = ocs["data"]
    else {
      throw CloudError.invalidResponse
    }
    // Reva supplies null after deleting a saved public link.
    let normalized: HTTPResponse
    if data is NSNull {
      ocs["data"] = []
      root["ocs"] = ocs
      normalized = try HTTPResponse(
        status: response.status, body: JSONSerialization.data(withJSONObject: root))
    } else {
      normalized = response
    }
    let rows = try ItemSharingParser.rows(normalized, resourceID: resourceID)
    guard rows.isEmpty else { throw CloudError.invalidResponse }
    return PublicLinkAcknowledgement(shareID: shareID)
  }

  private static func envelope(_ root: [String: Any], response: HTTPResponse) throws {
    guard var ocs = root["ocs"] as? [String: Any], var meta = ocs["meta"] as? [String: Any] else {
      throw CloudError.invalidResponse
    }
    // Reuse the inspection parser's strict HTTP/OCS status and continuation
    // rules before checking the action-specific data shape. The original total
    // is checked when the actual rows are parsed below.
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

  private static func object(_ response: HTTPResponse, maximumBytes: Int) throws -> [String: Any] {
    try Task.checkCancellation()
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.status == 200 else {
      if rejectionStatuses.contains(response.status) {
        throw PublicLinkError.serverRejected(response.status)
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
