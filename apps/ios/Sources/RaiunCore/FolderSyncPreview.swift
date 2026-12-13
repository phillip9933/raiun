import Foundation

/// A review is consumed before revalidation. A second command always needs a new comparison.
@MainActor
public final class FolderSyncPreview: Identifiable {
  public typealias Row = FolderSyncReview.Entry<FolderSyncDecision>
  public let id = UUID()
  public let pairID: UUID
  public let revision: UUID
  public let rows: [Row]
  public let expires: ContinuousClock.Instant
  private var consumed = false
  private var selection: Row?

  public enum Failure: Error, Equatable { case stale, manual, overlap }

  public enum Copy: Sendable, Equatable {
    case upload(FolderSyncDecision.Local)
    case uploadEdit(local: FolderSyncDecision.Local, previous: FolderSyncDecision.Baseline)
    case download(FolderSyncDecision.Remote)
    case restoreDevice(FolderSyncDecision.Remote, matching: FolderSyncDecision.Local)
    case restoreCloud(FolderSyncDecision.Local, previous: FolderSyncDecision.Remote)
    case saveServerCopy(FolderSyncDecision.ServerCopy)
  }

  public init(
    pairID: UUID, revision: UUID, rows: [Row],
    now: ContinuousClock.Instant = .now
  ) {
    self.pairID = pairID
    self.revision = revision
    self.rows = rows
    expires = now.advanced(by: .seconds(180))
  }

  public nonisolated static func copy(for row: Row) -> Copy? {
    guard FolderSyncReview.validCopyName(row.name) else { return nil }
    switch row.value {
    case .suggestUpload(let local, nil): return .upload(local)
    case .offerLocalEdit(let local, let previous):
      guard local != previous.local, FolderSyncReview.validLocalEditName(row.name) else {
        return nil
      }
      return .uploadEdit(local: local, previous: previous)
    case .suggestDownload(let remote, nil): return .download(remote)
    case .offerDeviceRestore(let saved): return .restoreDevice(saved.remote, matching: saved.local)
    case .offerCloudRestore(let saved): return .restoreCloud(saved.local, previous: saved.remote)
    case .offerServerCopy(let copy):
      guard let expected = FolderSyncReview.serverCopyName(for: row.name, remote: copy.remote),
        expected.utf8.elementsEqual(copy.destinationName.utf8)
      else { return nil }
      return .saveServerCopy(copy)
    default: return nil
    }
  }

  public func consume(
    _ row: Row, pairID: UUID, revision: UUID, now: ContinuousClock.Instant = .now
  ) throws -> Copy {
    guard !consumed else { throw Failure.stale }
    consumed = true
    guard now < expires, self.pairID == pairID, self.revision == revision,
      rows.contains(where: { $0.name.utf8.elementsEqual(row.name.utf8) && $0.value == row.value })
    else { throw Failure.stale }
    guard let copy = Self.copy(for: row) else { throw Failure.manual }
    selection = row
    return copy
  }

  public func confirm(
    _ row: Row, against fresh: FolderSyncPreview, now: ContinuousClock.Instant = .now
  ) throws {
    defer { selection = nil }
    guard let selection, selection.name.utf8.elementsEqual(row.name.utf8),
      selection.value == row.value, now < expires, self !== fresh,
      fresh.pairID == pairID, fresh.revision == revision,
      fresh.rows.contains(where: {
        $0.name.utf8.elementsEqual(row.name.utf8) && $0.value == row.value
      })
    else { throw Failure.stale }
  }
}
