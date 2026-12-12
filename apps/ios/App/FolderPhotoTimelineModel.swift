import Foundation
import RaiunCore

struct FolderPhotoTimelineDay: Identifiable {
  struct Photo: Identifiable {
    let item: CloudItem
    var id: Data { Data(item.id.utf8) }
  }

  let date: Date?
  private(set) var photos: [Photo]
  var id: Date? { date }

  static func grouped(
    _ items: [CloudItem], display: BrowserFileDisplay, calendar: Calendar,
    includeVideos: Bool = false
  ) -> [Self] {
    let eligible = items.compactMap { item -> (photo: Photo, modified: Date?)? in
      guard includes(item, display: display, includeVideos: includeVideos) else { return nil }
      return (Photo(item: item), modificationDate(of: item))
    }
    // Preserve the incoming order for equal timestamps, including unknown dates.
    let ordered = eligible.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
    var groups: [Self] = []
    for entry in ordered {
      let day = entry.modified.map { calendar.startOfDay(for: $0) }
      if let last = groups.indices.last, groups[last].date == day {
        groups[last].photos.append(entry.photo)
      } else {
        groups.append(Self(date: day, photos: [entry.photo]))
      }
    }
    return groups
  }

  static func includes(
    _ item: CloudItem, display: BrowserFileDisplay, includeVideos: Bool = false
  ) -> Bool {
    guard !item.isFolder, !item.isEncryptedBoundary, display.includes(item, matching: ""),
      !item.name.lowercased().hasSuffix(".vault"),
      !item.url.pathComponents.contains(where: { $0.lowercased().hasSuffix(".vault") }),
      let mediaType = normalizedMediaType(item)
    else { return false }
    return mediaType.hasPrefix("image/") || (includeVideos && mediaType.hasPrefix("video/"))
  }

  static func isVideo(_ item: CloudItem) -> Bool {
    normalizedMediaType(item)?.hasPrefix("video/") == true
  }

  private static func normalizedMediaType(_ item: CloudItem) -> String? {
    item.listedContentType?.prefix { $0 != ";" }
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  private static func modificationDate(of item: CloudItem) -> Date? {
    guard let date = item.modifiedAt, date.timeIntervalSince1970.isFinite,
      date.timeIntervalSince1970 > 0
    else { return nil }
    return date
  }
}
