import CoreFoundation
import Foundation

enum RecipientSearchParser {
  static let maximumBytes = 1_024 * 1_024
  // Four supported buckets (exact/regular users/groups), requested at 50.
  // This is a parser bound, not a promise about the server's directory size.
  static let maximumRows = 200

  static func parse(
    _ response: HTTPResponse, context: RecipientSearchContext, membersOnly: Bool = false
  ) throws
    -> RecipientSearchPage
  {
    try Task.checkCancellation()
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    let root: [String: Any]
    do {
      guard let object = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
      else { throw CloudError.invalidResponse }
      root = object
    } catch { throw CloudError.invalidResponse }
    guard let ocs = root["ocs"] as? [String: Any], let meta = ocs["meta"] as? [String: Any],
      let rawStatus = meta["statuscode"]
    else { throw CloudError.invalidResponse }
    let status = try integer(rawStatus)
    guard [100, 200].contains(status) else { throw ItemSharingError.ocs(status) }
    guard let data = ocs["data"] as? [String: Any] else { throw CloudError.invalidResponse }
    var containers: [([String: Any], Bool)] = []
    if let raw = data["exact"] {
      guard let exact = raw as? [String: Any] else { throw CloudError.invalidResponse }
      containers.append((exact, true))
    }
    containers.append((data, false))
    var rows = 0
    var hasSupportedBucket = false
    var keys = Set<Data>()
    var identityTypes = [Data: Bool]()
    var recipients: [ShareRecipient] = []
    for (container, exact) in containers {
      for (bucket, kind) in [("users", RecipientKind.user), ("groups", .group)] {
        guard let raw = container[bucket] else { continue }
        hasSupportedBucket = true
        guard let values = raw as? [Any] else { throw CloudError.invalidResponse }
        rows += values.count
        guard rows <= maximumRows else { throw CloudError.responseTooLarge }
        for value in values {
          try Task.checkCancellation()
          let recipient = try recipient(value, kind: kind, exact: exact, context: context)
          if membersOnly {
            guard kind == .user else { continue }
            let isMember = try ordinaryUser(value)
            if let previous = identityTypes[recipient.key], previous != isMember {
              throw CloudError.invalidResponse
            }
            identityTypes[recipient.key] = isMember
            guard isMember else { continue }
          }
          if keys.insert(recipient.key).inserted { recipients.append(recipient) }
        }
      }
    }
    guard hasSupportedBucket else { throw CloudError.invalidResponse }
    try Task.checkCancellation()
    // Remote buckets/continuations are never fetched or promoted to users.
    // Coverage remains explicitly first-page even when every bucket is empty.
    return RecipientSearchPage(
      context: context, recipients: recipients, status: .firstPageRefineSearch)
  }

  private static func ordinaryUser(_ value: Any) throws -> Bool {
    guard let row = value as? [String: Any], let fields = row["value"] as? [String: Any],
      let type = fields["shareType"], let userType = fields["userType"],
      try integer(type) == 0, try integer(userType) == 0
    else { return false }
    return try text(fields["shareWithProvider"]) == nil
  }

  private static func recipient(
    _ value: Any, kind: RecipientKind, exact: Bool, context: RecipientSearchContext
  ) throws -> ShareRecipient {
    guard let row = value as? [String: Any], let values = row["value"] as? [String: Any],
      let id = try text(values["shareWith"]), !id.isEmpty
    else { throw CloudError.invalidResponse }
    if let rawType = values["shareType"] {
      guard try integer(rawType) == kind.rawValue else { throw CloudError.invalidResponse }
    }
    return ShareRecipient(
      context: context, kind: kind, id: id, label: try text(row["label"]) ?? id,
      additionalInfo: try text(values["shareWithAdditionalInfo"]), exact: exact)
  }

  private static func text(_ raw: Any?) throws -> String? {
    guard let raw, !(raw is NSNull) else { return nil }
    guard let value = raw as? String, value.utf8.count <= 4_096,
      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidResponse }
    return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
  }

  private static func integer(_ raw: Any) throws -> Int {
    let source: String
    if let value = raw as? String {
      source = value
    } else if let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
      source = value.stringValue
    } else {
      throw CloudError.invalidResponse
    }
    guard !source.isEmpty, source.utf8.count <= 4,
      source.utf8.allSatisfy({ (48...57).contains($0) }), let result = Int(source)
    else { throw CloudError.invalidResponse }
    return result
  }
}
