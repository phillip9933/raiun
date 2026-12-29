import Foundation
import SwiftUI
import UniformTypeIdentifiers

protocol TransferFilterChoice: CaseIterable, Hashable {
  var label: LocalizedStringKey { get }
}

/// Presentation-only filters. Account admission and bulk operations use the full account inventory.
struct TransferListFilters {
  enum Direction: String, TransferFilterChoice {
    case all, uploads, downloads
    var label: LocalizedStringKey {
      switch self {
      case .all: "All transfers"
      case .uploads: "Uploads"
      case .downloads: "Downloads"
      }
    }
  }
  enum FileType: String, TransferFilterChoice {
    case all, images, videos, documents, audio, other
    var label: LocalizedStringKey {
      switch self {
      case .all: "All file types"
      case .images: "Images"
      case .videos: "Videos"
      case .documents: "Documents"
      case .audio: "Audio"
      case .other: "Other"
      }
    }
  }
  enum Status: String, TransferFilterChoice {
    case all, active, attention, succeeded, cancelled
    var label: LocalizedStringKey {
      switch self {
      case .all: "All statuses"
      case .active: "Active & queued"
      case .attention: "Needs attention"
      case .succeeded: "Succeeded"
      case .cancelled: "Cancelled"
      }
    }
  }
  enum DateRange: String, TransferFilterChoice {
    case all, today, week, month, custom
    var label: LocalizedStringKey {
      switch self {
      case .all: "Any date"
      case .today: "Today"
      case .week: "Past 7 days"
      case .month: "Past 30 days"
      case .custom: "Custom date range"
      }
    }
    var days: Int? {
      switch self {
      case .all, .custom: nil
      case .today: 1
      case .week: 7
      case .month: 30
      }
    }
  }
  var direction: Direction = .all
  var fileType: FileType = .all
  var status: Status = .all
  var date: DateRange = .all
  private(set) var customStart: Date?
  private(set) var customEnd: Date?

  /// Commit only complete, ordered local-day drafts. Cancel never calls this method.
  mutating func setCustomDates(start: Date, end: Date, calendar: Calendar = .current) -> Bool {
    let first = calendar.startOfDay(for: start)
    let last = calendar.startOfDay(for: end)
    guard first <= last, calendar.date(byAdding: .day, value: 1, to: last) != nil else {
      return false
    }
    customStart = first
    customEnd = last
    date = .custom
    return true
  }

  func matches(_ entry: TransferEntry, now: Date = Date(), calendar: Calendar = .current) -> Bool {
    if direction == .uploads && entry.transferDirection != .upload { return false }
    if direction == .downloads && entry.transferDirection != .download { return false }
    if fileType != .all && Self.classify(entry) != fileType { return false }
    switch status {
    case .all: break
    case .active: if !entry.status.isActive { return false }
    case .attention: if !TransferDownloadRetryPolicy.needsAttention(entry) { return false }
    case .succeeded:
      if entry.status != .completed && entry.status != .alreadyPresent { return false }
    case .cancelled: if entry.status != .cancelled { return false }
    }
    if date == .custom {
      guard let customStart, let customEnd,
        let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: customEnd)),
        entry.startedAt >= calendar.startOfDay(for: customStart), entry.startedAt < end
      else { return false }
    } else if let days = date.days {
      let today = calendar.startOfDay(for: now)
      guard let start = calendar.date(byAdding: .day, value: 1 - days, to: today),
        let end = calendar.date(byAdding: .day, value: 1, to: today),
        entry.startedAt >= start, entry.startedAt < end
      else { return false }
    }
    return true
  }

  private static func classify(_ entry: TransferEntry) -> FileType {
    let mime = entry.item.listedContentType?.split(separator: ";").first?
      .trimmingCharacters(in: .whitespaces).lowercased()
    let suffix = (entry.item.name as NSString).pathExtension.lowercased()
    let type =
      mime.flatMap { $0 == "application/octet-stream" ? nil : UTType(mimeType: $0) }
      ?? UTType(filenameExtension: suffix)
    if mime?.hasPrefix("image/") == true || type?.conforms(to: .image) == true { return .images }
    if mime?.hasPrefix("video/") == true || type?.conforms(to: .movie) == true { return .videos }
    if mime?.hasPrefix("audio/") == true || type?.conforms(to: .audio) == true { return .audio }
    let documents = [
      "pdf", "txt", "md", "markdown", "ocnote", "rtf", "csv", "doc", "docx", "xls", "xlsx", "ppt",
      "pptx", "odt", "ods", "odp", "epub",
    ]
    if mime?.hasPrefix("text/") == true || type?.conforms(to: .text) == true
      || type?.conforms(to: .pdf) == true || documents.contains(suffix)
    {
      return .documents
    }
    return .other
  }
}
