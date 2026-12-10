import Foundation

/// Volatile display hints from the existing drive listing. Never authority or persisted identity.
public struct CloudSpacePresentation: Sendable {
  public let description: String?
  public let ownerName: String?
  public let totalBytes: Int64?
  public let usedBytes: Int64?
  /// Server-reported usage, retained even when it is above the quota total.
  public let reportedUsedBytes: Int64?
  public let remainingBytes: Int64?

  enum Keys: String, CodingKey {
    case description, owner, user, displayName, quota, total, used, remaining
  }

  init(from decoder: any Decoder) {
    let values = try? decoder.container(keyedBy: Keys.self)
    description = Self.label(try? values?.decode(String.self, forKey: .description), limit: 512)
    let owner = try? values?.nestedContainer(keyedBy: Keys.self, forKey: .owner)
    let user = try? owner?.nestedContainer(keyedBy: Keys.self, forKey: .user)
    ownerName = Self.label(try? user?.decode(String.self, forKey: .displayName), limit: 128)
    let quota = try? values?.nestedContainer(keyedBy: Keys.self, forKey: .quota)
    let total = Self.bytes(try? quota?.decode(Int64.self, forKey: .total))
    let used = Self.bytes(try? quota?.decode(Int64.self, forKey: .used))
    let remaining = Self.bytes(try? quota?.decode(Int64.self, forKey: .remaining))
    totalBytes = total
    reportedUsedBytes = used
    // Inconsistent counts are unknown; never draw an invalid capacity indicator.
    usedBytes = used.flatMap { count in total.map { count <= $0 } == false ? nil : count }
    remainingBytes = remaining.flatMap { count in total.map { count <= $0 } == false ? nil : count }
  }

  private static func label(_ value: String?, limit: Int) -> String? {
    guard let value, value.utf8.count <= limit * 4, value.count <= limit,
      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func bytes(_ value: Int64?) -> Int64? {
    value.flatMap { $0 >= 0 ? $0 : nil }
  }
}
