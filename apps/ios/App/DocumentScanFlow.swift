import Foundation

/// The save form displays the final extension separately. Keep dots inside
/// the name when switching between a PDF and one or more JPEG files.
enum ScanFileName {
  static func base(_ input: String) -> String {
    let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let suffixes = [".pdf", ".jpg", ".jpeg"]
    guard let suffix = suffixes.first(where: { name.lowercased().hasSuffix($0) }) else {
      return name
    }
    return String(name.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// The camera is the first screen. Only its current capture may open the save form.
enum DocumentScanFlow<Pages> {
  enum Problem { case unsupported, denied, failed, pageCount }

  case camera(UUID)
  case problem(Problem)
  case review(Pages)
  case batch
  case closed

  init() { self = .camera(UUID()) }

  var capturing: Bool {
    if case .camera = self { return true }
    return false
  }

  var retainsPagesDuringInterruption: Bool {
    if case .review = self { return true }
    return false
  }

  mutating func finish(
    _ id: UUID, pages: Pages, count: Int, maximum: Int, active: Bool
  ) {
    guard case .camera(id) = self else { return }
    guard active else {
      self = .closed
      return
    }
    self = count > 0 && count <= maximum ? .review(pages) : .problem(.pageCount)
  }

  mutating func fail(_ id: UUID, reason: Problem) {
    guard case .camera(id) = self else { return }
    self = .problem(reason)
  }

  mutating func cancel(_ id: UUID) {
    guard case .camera(id) = self else { return }
    self = .closed
  }
}
