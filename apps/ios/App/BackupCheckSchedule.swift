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
    let scheduleRevision: UUID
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
      // A refresh already queued for this session is still a valid fallback.
      if currentRequest != session {
        BackupCheckBackgroundRuntime.cancel()
        currentRequest = nil
        requestedDue = nil
      }
      retrySubmissionAt = ContinuousClock.now.advanced(by: .seconds(60))
      backgroundUnavailable = true
    }
  }

  func rearmBackground(_ session: BackgroundSession, saved: [BackupScheduleDeadline]) {
    configureBackground(session, due: next(saved)?.rearmedBackgroundDate())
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

  func runClaimed(
    _ due: BackupScheduleDeadline, current: () -> Bool,
    moveDeadline: (BackupScheduleDeadline, Date) throws -> BackupScheduleDeadline,
    rearmBackground: (() throws -> Void)?, check: @MainActor () async -> Status?
  ) async -> Bool {
    let id = due.consentID
    guard running == id else { return false }
    var status: Status?
    defer { finish(id, status: status) }
    guard current() else { return false }
    do {
      // Leave a durable delay and an OS wake before the source check can expire.
      // Per-file receipts independently prevent replay of an admitted write.
      let claim = try moveDeadline(
        due, Date.now.addingTimeInterval(BackupScheduleDeadline.interruptionDelay))
      guard current() else { return false }
      try rearmBackground?()
      guard current() else { return false }
      let checked = await check()
      guard current() else { return true }
      status = checked
      if status != nil {
        _ = try moveDeadline(claim, Date.now.addingTimeInterval(BackupScheduleDeadline.interval))
        if current() { try rearmBackground?() }
      }
      return true
    } catch {
      if current() { status = .checkFailed }
      return false
    }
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
