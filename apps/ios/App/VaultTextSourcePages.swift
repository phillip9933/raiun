#if RAIUN_VAULT_LINKED
  import Foundation

  /// In-memory source pages. Keep boundaries fixed while typing so a change on
  /// one page can never shift part of the next page into the active text field.
  struct VaultTextSourcePages {
    private static let bom = Data([0xef, 0xbb, 0xbf])
    static let pageTarget = 32 * 1_024

    private let prefix: Data
    private let limit: Int
    private var parts: [String]
    private var savedParts: [String]
    private var changed = Set<Int>()
    private let perPageLimit: Int
    private(set) var index = 0
    private(set) var pageID = UUID()
    // A confirmation applies to the complete document as it was presented.
    private(set) var revision = UUID()
    private(set) var byteCount: Int

    var count: Int { parts.count }
    var current: String { parts[index] }
    var isEmpty: Bool { byteCount == prefix.count }
    var fullText: String { parts.joined() }
    var hasEdits: Bool { !changed.isEmpty }
    var bytes: Data {
      var result = prefix
      result.reserveCapacity(byteCount)
      for page in parts { result.append(contentsOf: page.utf8) }
      return result
    }

    init?(bytes: Data, limit: Int, boundedPages: Bool = false) {
      guard bytes.count <= limit, Self.isPlainText(bytes) else { return nil }
      let prefix = bytes.starts(with: Self.bom) ? Self.bom : Data()
      guard let source = String(bytes: bytes.dropFirst(prefix.count), encoding: .utf8) else {
        return nil
      }
      let parts = Self.split(source)
      let pageLimit = boundedPages ? 2 * Self.pageTarget : limit
      guard parts.allSatisfy({ $0.utf8.count <= pageLimit }) else { return nil }
      self.limit = limit
      self.perPageLimit = pageLimit
      self.prefix = prefix
      byteCount = bytes.count
      self.parts = parts
      savedParts = parts
    }

    private static func isPlainText(_ bytes: some Sequence<UInt8>) -> Bool {
      bytes.allSatisfy { $0 >= 32 || $0 == 9 || $0 == 10 || $0 == 13 }
    }

    private static func split(_ source: String) -> [String] {
      guard source.utf8.count > pageTarget else { return [source] }
      var pages: [String] = []
      var start = source.startIndex
      var length = 0
      // A long line can span pages. A single grapheme or CRLF must stay intact.
      for index in source.indices {
        let next = source.index(after: index)
        length += source[index..<next].utf8.count
        if length >= pageTarget || (length >= pageTarget / 2 && source[index].isNewline) {
          pages.append(String(source[start..<next]))
          start = next
          length = 0
        }
      }
      if start < source.endIndex { pages.append(String(source[start...])) }
      return pages
    }

    mutating func move(to target: Int, from token: UUID) -> Bool {
      guard pageID == token, target != index, parts.indices.contains(target) else { return false }
      index = target
      pageID = UUID()
      return true
    }

    mutating func replace(_ next: String, on token: UUID) -> Bool {
      let otherBytes = byteCount - current.utf8.count
      guard token == pageID, next.utf8.count <= min(perPageLimit, limit - otherBytes),
        Self.isPlainText(next.utf8)
      else { return false }
      if current.utf8.elementsEqual(next.utf8) { return true }
      revision = UUID()
      parts[index] = next
      byteCount = otherBytes + next.utf8.count
      if next.utf8.elementsEqual(savedParts[index].utf8) {
        changed.remove(index)
      } else {
        changed.insert(index)
      }
      return true
    }

    mutating func markSaved() {
      savedParts = parts
      changed.removeAll()
    }

    func fits(_ text: String) -> Bool {
      text.utf8.count <= min(perPageLimit, limit - byteCount + current.utf8.count)
    }
  }
#endif
