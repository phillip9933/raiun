import Foundation

enum PublicLinkPolicy {
  static func validate(
    _ draft: PublicLinkDraft, capabilities: ItemSharingCapabilities, now: Date = Date()
  ) throws {
    guard !draft.password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw PublicLinkError.passwordRequired
    }
    guard text(draft.label, maximum: 256), text(draft.password, maximum: 4_096) else {
      throw PublicLinkError.invalidDraft
    }
    guard capabilities.sharingEnabled, capabilities.publicLinksEnabled,
      capabilities.publicLinkPasswordSupported
    else { throw PublicLinkError.unsupported }
    guard let expiry = draft.expiryString else {
      guard !capabilities.publicLinkExpirationEnforced else { throw PublicLinkError.invalidDraft }
      return
    }
    guard capabilities.publicLinkExpirationSupported else { throw PublicLinkError.unsupported }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let bytes = Array(expiry.utf8)
    guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45,
      bytes.enumerated().allSatisfy({
        [4, 7].contains($0.offset) || (48...57).contains($0.element)
      }),
      let year = Int(expiry.prefix(4)), year >= 1,
      let month = Int(expiry.dropFirst(5).prefix(2)),
      let day = Int(expiry.suffix(2)),
      let date = calendar.date(from: DateComponents(year: year, month: month, day: day)),
      calendar.component(.year, from: date) == year,
      calendar.component(.month, from: date) == month,
      calendar.component(.day, from: date) == day
    else { throw PublicLinkError.invalidDraft }
    let today = calendar.startOfDay(for: now)
    guard date > today else { throw PublicLinkError.invalidDraft }
    if capabilities.publicLinkExpirationEnforced,
      let maximum = capabilities.publicLinkExpirationDays
    {
      guard date.timeIntervalSince(today) / 86_400 <= Double(maximum) else {
        throw PublicLinkError.invalidDraft
      }
    }
  }

  static func managedRow(_ rows: [ItemShareRow], shareID: String, item: CloudItem) throws
    -> ItemShareRow
  {
    _ = try encodedID(shareID)
    let matches = rows.filter { $0.id.utf8.elementsEqual(shareID.utf8) }
    guard matches.count == 1, let row = matches.first, row.kind == .publicLink,
      row.association == .inspectedResource, row.isFolder == item.isFolder,
      case .recognizedBits(let permissions) = row.permissions,
      (item.isFolder ? [1, 4, 5, 15] : [1, 3]).contains(permissions)
    else { throw PublicLinkError.unverifiedShare }
    return row
  }

  static func text(_ value: String, maximum: Int) -> Bool {
    value.utf8.count <= maximum
      && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }

  static func encodedID(_ value: String) throws -> String {
    let characters = CharacterSet(
      charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~!$")
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      text(value, maximum: 4_096), !value.contains("\\"),
      !value.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
        $0.isEmpty || $0 == "." || $0 == ".."
      }), let encoded = value.addingPercentEncoding(withAllowedCharacters: characters)
    else { throw PublicLinkError.unverifiedShare }
    return encoded
  }
}
