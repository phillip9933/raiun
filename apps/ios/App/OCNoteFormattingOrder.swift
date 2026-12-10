enum OCNoteFormattingOrder {
  static func ordered(defaults: [String], saved: [String]) -> [String] {
    let known = Set(defaults)
    var seen: Set<String> = []
    let savedOrder = saved.filter { known.contains($0) && seen.insert($0).inserted }
    return savedOrder + defaults.filter { seen.insert($0).inserted }
  }
}
