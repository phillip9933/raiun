import Combine
import Foundation
import RaiunCore

/// Tracks one scheduled source check at a time across all open scenes.
@MainActor
final class BackupCheckSchedule: ObservableObject {
  enum Status: Equatable {
    case noCandidates, review, checkFailed, cameraLimit
    case automaticResult(Int)
    case automaticStopped
    case folderMissing, folderUnconfirmed, folderLimit
  }

  struct BackgroundSession: Equatable {
    let accountGeneration: UUID
    let appLockEpoch: UUID
  }

  struct Due {
    let saved: BackupScheduleDeadline
    let deadline: ContinuousClock.Instant
    let backgroundDate: Date

    func rearmedBackgroundDate(
      now: ContinuousClock.Instant = .now, wallTime: Date = .now
    ) -> Date {
      let delay = now.duration(to: deadline).components
      let seconds = Double(delay.seconds) + Double(delay.attoseconds) / 1e18
      return wallTime.addingTimeInterval(max(0, seconds))
    }
  }

  @Published private(set) var backgroundUnavailable = false
  private var currentRequest: BackgroundSession?
  private var requestedDue: Date?
  private var retrySubmissionAt: ContinuousClock.Instant?
  private var previousRefreshAvailability: Bool?

  func configureBackground(_ session: BackgroundSession?, due: Date?) {
    guard let session, let due else {
      BackupCheckBackgroundRuntime.cancel()
      currentRequest = nil
      requestedDue = nil
      retrySubmissionAt = nil
      previousRefreshAvailability = nil
      backgroundUnavailable = false
      return
    }
    let available = BackupCheckBackgroundRuntime.canRefresh
    if previousRefreshAvailability != available { retrySubmissionAt = nil }
    previousRefreshAvailability = available
    guard available else {
      if currentRequest != nil { BackupCheckBackgroundRuntime.cancel() }
      currentRequest = nil
      requestedDue = nil
      backgroundUnavailable = true
      return
    }
    guard session != currentRequest || due != requestedDue else { return }
    guard retrySubmissionAt.map({ $0 <= .now }) ?? true else { return }
    do {
      try BackupCheckBackgroundRuntime.submit(due: due)
      currentRequest = session
      requestedDue = due
      retrySubmissionAt = nil
      backgroundUnavailable = false
    } catch {
      BackupCheckBackgroundRuntime.cancel()
      currentRequest = nil
      requestedDue = nil
      retrySubmissionAt = ContinuousClock.now.advanced(by: .seconds(60))
      backgroundUnavailable = true
    }
  }

  func foregroundWake(before due: ContinuousClock.Instant) -> ContinuousClock.Instant {
    min(due, retrySubmissionAt ?? due)
  }

  func takeBackgroundSession() -> BackgroundSession? {
    defer {
      currentRequest = nil
      requestedDue = nil
    }
    return currentRequest
  }

  @Published private(set) var statuses: [UUID: Status] = [:]
  private var deadlines: [UUID: Due] = [:]
  private var running: UUID?

  func next(
    _ saved: [BackupScheduleDeadline], now: ContinuousClock.Instant = .now, wallTime: Date = .now
  ) -> Due? {
    let admitted = Set(saved.map(\.consentID))
    deadlines = deadlines.filter { admitted.contains($0.key) }
    if statuses.keys.contains(where: { !admitted.contains($0) }) {
      statuses = statuses.filter { admitted.contains($0.key) }
    }
    var next: Due?
    for record in saved {
      let id = record.consentID
      let due: Due
      if let current = deadlines[id], current.saved == record {
        due = current
      } else {
        // Reuse continuous time during a process. On relaunch a wall-clock jump
        // backwards can defer a scan for at most one normal interval.
        let remaining = max(
          0, min(BackupScheduleDeadline.interval, record.due.timeIntervalSince(wallTime)))
        due = Due(
          saved: record, deadline: now.advanced(by: .seconds(remaining)),
          backgroundDate: wallTime.addingTimeInterval(remaining))
        deadlines[id] = due
      }
      if next.map({ due.deadline < $0.deadline }) ?? true { next = due }
    }
    return next
  }

  func claim(_ due: Due, now: ContinuousClock.Instant = .now) -> Bool {
    let id = due.saved.consentID
    guard running == nil, deadlines[id]?.saved == due.saved, due.deadline <= now else {
      return false
    }
    running = id
    return true
  }

  @Published private(set) var runningUpload: UUID?

  func markUploading(_ id: UUID) {
    guard running == id else { return }
    runningUpload = id
  }

  func finish(_ id: UUID, status: Status?) {
    guard running == id else { return }
    running = nil
    runningUpload = nil
    guard deadlines[id] != nil, let status else { return }
    statuses[id] = status
  }
}
