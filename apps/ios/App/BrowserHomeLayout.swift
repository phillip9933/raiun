import Foundation

enum BrowserHomeSection: String, CaseIterable {
  case quickAccess, recents, favorites, backups, storage
}

struct BrowserHomeLayout: Equatable {
  static let storageKey = "browserHomeLayout"

  var startOnHome: Bool
  private(set) var sections: [BrowserHomeSection]

  init(startOnHome: Bool = false, sections: [BrowserHomeSection] = BrowserHomeSection.allCases) {
    self.startOnHome = startOnHome
    var seen = Set<BrowserHomeSection>()
    let unique = sections.filter { seen.insert($0).inserted }
    self.sections = unique.isEmpty ? BrowserHomeSection.allCases : unique
  }

  init(stored: String) {
    let fields = stored.split(separator: "|", omittingEmptySubsequences: false)
    guard fields.count == 3, fields[0] == "1", fields[1] == "0" || fields[1] == "1" else {
      self.init()
      return
    }
    self.init(
      startOnHome: fields[1] == "1",
      sections: fields[2].split(separator: ",").compactMap {
        BrowserHomeSection(rawValue: String($0))
      })
  }

  var stored: String {
    "1|\(startOnHome ? 1 : 0)|\(sections.map(\.rawValue).joined(separator: ","))"
  }

  mutating func setVisible(_ section: BrowserHomeSection, _ visible: Bool) {
    if visible, !sections.contains(section) {
      sections.append(section)
    } else if !visible, sections.count > 1 {
      sections.removeAll { $0 == section }
    }
  }

  mutating func move(_ section: BrowserHomeSection, by offset: Int) {
    guard offset == -1 || offset == 1, let index = sections.firstIndex(of: section),
      sections.indices.contains(index + offset)
    else { return }
    sections.swapAt(index, index + offset)
  }
}
