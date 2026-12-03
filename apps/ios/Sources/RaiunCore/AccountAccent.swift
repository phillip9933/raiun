/// The shared Android/iOS account palette, ordered for stable automatic selection.
public enum AccountAccent: String, CaseIterable, Sendable {
  case teal, jade, purple, rose, amber, blue, forest, plum

  public static func automatic(for accountID: String) -> Self {
    // Match Android's 31-based UTF-16 hash and positive palette index.
    let hash = accountID.utf16.reduce(Int32(0)) { $0 &* 31 &+ Int32($1) }
    let palette = allCases
    let index = Int(hash) % palette.count
    return palette[(index + palette.count) % palette.count]
  }
}
