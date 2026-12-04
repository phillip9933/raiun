import Foundation

/// Single-owner session policy. Device authentication and persistent settings belong to the app.
/// Construct only from validated settings; unreadable settings must block before initialization.
/// Each new instance starts a new session; neither grants nor attempts are Codable.
public struct AppLockPolicy: Sendable {
  public enum BackgroundDelay: Int, CaseIterable, Sendable {
    case immediate = 0
    case oneMinute = 1
    case fiveMinutes = 5
    case thirtyMinutes = 30
  }

  public struct Permit: Equatable, Sendable {
    fileprivate let revision: UUID
  }

  public struct AuthenticationAttempt: Equatable, Sendable {
    fileprivate let id: UUID
  }

  public let enabled: Bool
  public let backgroundDelay: BackgroundDelay
  private var active = false
  private var inBackground = true
  private var protectedDataAvailable = false
  private var authenticated = false
  private var revision = UUID()
  private var pendingAttempt: UUID?
  private var backgroundDeadline: TimeInterval?
  private var lastTime: TimeInterval?

  public init(enabled: Bool = false, backgroundDelay: BackgroundDelay = .immediate) {
    self.enabled = enabled
    self.backgroundDelay = backgroundDelay
  }

  /// Disabled app lock preserves existing admission; device file protection remains independent.
  public var canAccess: Bool {
    !enabled || (active && protectedDataAvailable && authenticated)
  }

  public var isAuthenticationPending: Bool { pendingAttempt != nil }

  public func permit() -> Permit? { canAccess ? Permit(revision: revision) : nil }

  public func accepts(_ permit: Permit) -> Bool {
    canAccess && permit.revision == revision
  }

  public mutating func becameActive(at time: TimeInterval) {
    guard observe(time) else { return }
    if inBackground {
      if enabled && !(authenticated && backgroundDeadline.map({ time < $0 }) == true) { lock() }
      inBackground = false
      backgroundDeadline = nil
    }
    active = true
  }

  /// Temporary system interruptions pause access without cancelling their own auth prompt.
  public mutating func becameInactive() { active = false }

  /// Enabled policy revokes operation permits even when its auth grant survives a grace period.
  /// Disabled policy keeps callbacks admitted; a new instance rejects its old permits.
  public mutating func enteredBackground(at time: TimeInterval) {
    active = false
    let wasInBackground = inBackground
    inBackground = true
    guard observe(time), enabled, !wasInBackground else { return }
    revision = UUID()
    pendingAttempt = nil
    let deadline = time + Double(backgroundDelay.rawValue) * 60
    guard authenticated, deadline.isFinite, deadline > time else {
      lock()
      return
    }
    backgroundDeadline = deadline
  }

  public mutating func setProtectedDataAvailable(_ available: Bool) {
    protectedDataAvailable = available
    if !available { lock() }
  }

  public mutating func beginAuthentication() -> AuthenticationAttempt? {
    guard enabled, active, !inBackground, protectedDataAvailable,
      !authenticated, pendingAttempt == nil
    else { return nil }
    let attempt = UUID()
    pendingAttempt = attempt
    return AuthenticationAttempt(id: attempt)
  }

  /// The app must wait for an active scene before delivering a successful native callback.
  @discardableResult
  public mutating func finishAuthentication(
    _ attempt: AuthenticationAttempt, succeeded: Bool
  ) -> Bool {
    guard pendingAttempt == attempt.id else { return false }
    pendingAttempt = nil
    guard succeeded, active, !inBackground, protectedDataAvailable else { return false }
    authenticated = true
    revision = UUID()
    return true
  }

  public mutating func cancelAuthentication() { pendingAttempt = nil }

  public mutating func lock() {
    revision = UUID()
    authenticated = false
    pendingAttempt = nil
    backgroundDeadline = nil
  }

  /// Supply monotonic elapsed seconds, not dates. Invalid time fails closed when enabled.
  private mutating func observe(_ time: TimeInterval) -> Bool {
    guard time.isFinite, time >= 0, lastTime.map({ time >= $0 }) ?? true else {
      lock()
      active = false
      return false
    }
    lastTime = time
    return true
  }
}
