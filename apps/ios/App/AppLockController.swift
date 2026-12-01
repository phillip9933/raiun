import Combine
import Foundation
import RaiunCore
import UIKit

enum AppLockAccessError: Error, Equatable {
  case unavailable
  case recoveryRequired
}

/// One process-local policy owner. Content preparation is required in addition to authentication.
@MainActor
final class AppLockController: ObservableObject {
  // Synthesize Combine's publisher without an actor-isolated protocol witness.
  // Notify only after authoritative state changes; observers never read this signal.
  @Published private var notification = false
  enum Phase: Equatable {
    case bootstrapping, locked, authenticating, draining, preparing, ready, blocked
  }

  struct Admission: Sendable {
    fileprivate let epoch: UUID
    fileprivate let permit: AppLockPolicy.Permit
  }

  struct Preparation: Sendable {
    fileprivate let epoch: UUID
  }

  private struct Unlock {
    let epoch: UUID
    let attempt: AppLockPolicy.AuthenticationAttempt
    var result: Result<Void, DeviceAuthenticationError>?
  }

  private(set) var phase = Phase.bootstrapping
  private var policy: AppLockPolicy?
  private var preferences: AppLockPreferences?
  private var epoch = UUID()
  private var active = false
  private var protectedDataAvailable = false
  private var unlock: Unlock?
  private var retiring: Task<Void, Never>?
  private var readmission: Task<Void, Never>?
  private weak var owner: AppStore?
  private let settings: AppLockPreferencesStore
  private let authentication: DeviceAuthentication
  #if DEBUG
    // DEV-LIMIT(IOS-015): Hosted fixture configuration has no Release entry point.
    static let testMarker = "RaiunAppLockControllerHostedFixture-v1"
    private var hostedFixture = false
    private let testInitialState: (active: Bool, protectedData: Bool)?

    init(
      testSettings: AppLockPreferencesStore, authentication: DeviceAuthentication,
      active: Bool = true, protectedDataAvailable: Bool = true
    ) {
      settings = testSettings
      self.authentication = authentication
      testInitialState = (active, protectedDataAvailable)
    }

    static func hostedReadyDisabled() -> AppLockController {
      let controller = AppLockController()
      _ = controller.adoptHostedFixtureIfFresh()
      return controller
    }

    @discardableResult
    func adoptHostedFixtureIfFresh() -> Bool {
      if hostedFixture { return contentIsReady }
      guard phase == .bootstrapping, policy == nil else { return false }
      hostedFixture = true
      preferences = AppLockPreferences()
      policy = AppLockPolicy()
      active = true
      protectedDataAvailable = true
      policy?.setProtectedDataAvailable(true)
      policy?.becameActive(at: 0)
      setPhase(.ready)
      return contentIsReady
    }

    func beginHostedPreparation() throws -> Preparation {
      guard hostedFixture, phase == .locked else { throw AppLockAccessError.unavailable }
      setPhase(.preparing)
      return Preparation(epoch: epoch)
    }

    func commitHostedPreparation(_ preparation: Preparation) throws -> Admission {
      try requirePreparation(preparation)
      setPhase(.ready)
      return try captureAdmission()
    }

    func waitForReadmission() async { await readmission?.value }
  #endif

  init() {
    settings = AppLockPreferencesStore()
    authentication = DeviceAuthentication()
    #if DEBUG
      testInitialState = nil
    #endif
  }

  func attach(_ owner: AppStore) {
    precondition(self.owner == nil || self.owner === owner)
    self.owner = owner
  }

  var contentIsReady: Bool { phase == .ready && policy?.canAccess == true }

  func captureAdmission() throws -> Admission {
    guard contentIsReady, let permit = policy?.permit() else {
      throw AppLockAccessError.unavailable
    }
    return Admission(epoch: epoch, permit: permit)
  }

  func accepts(_ admission: Admission) -> Bool {
    contentIsReady && admission.epoch == epoch && policy?.accepts(admission.permit) == true
  }

  func require(_ admission: Admission) throws {
    try Task.checkCancellation()
    guard accepts(admission) else { throw AppLockAccessError.unavailable }
  }

  func requirePreparation(_ preparation: Preparation) throws {
    try Task.checkCancellation()
    guard phase == .preparing, preparation.epoch == epoch,
      policy?.canAccess == true, protectedDataAvailable
    else { throw AppLockAccessError.unavailable }
  }

  func bootstrap() async {
    guard phase == .bootstrapping else { return }
    do {
      let saved = try settings.read()
      preferences = saved
      policy = AppLockPolicy(enabled: saved.enabled, backgroundDelay: saved.backgroundDelay)
      active = UIApplication.shared.applicationState == .active
      protectedDataAvailable = UIApplication.shared.isProtectedDataAvailable
      #if DEBUG
        if let testInitialState {
          active = testInitialState.active
          protectedDataAvailable = testInitialState.protectedData
        }
      #endif
      policy?.setProtectedDataAvailable(protectedDataAvailable)
      if active { policy?.becameActive(at: ProcessInfo.processInfo.systemUptime) }
      guard !saved.enabled else {
        setPhase(.locked)
        return
      }
      await prepareContent()
    } catch {
      block()
    }
  }

  /// No lifecycle observer is installed here; per-scene production activation is separate.
  func becameInactive() {
    active = false
    policy?.becameInactive()
    notification.toggle()
  }

  func becameActive(at time: TimeInterval) async {
    let target = epoch
    active = true
    policy?.becameActive(at: time)
    if policy?.enabled == true, policy?.canAccess == false, phase == .ready { seal() }
    if unlock?.result != nil {
      completeUnlock()
      await readmission?.value
      return
    }
    await readmission?.value
    guard epoch == target, active else { return }
    if policy?.canAccess == true, phase == .locked { await prepareContent() }
    notification.toggle()
  }

  func enteredBackground(at time: TimeInterval) {
    active = false
    policy?.enteredBackground(at: time)
    guard policy?.enabled == true else { return }
    seal()
  }

  func protectedDataChanged(_ available: Bool) {
    protectedDataAvailable = available
    policy?.setProtectedDataAvailable(available)
    if !available { lock() }
  }

  func lock() {
    guard policy != nil else {
      block()
      return
    }
    policy?.lock()
    seal()
  }

  func requestUnlock() {
    guard phase == .locked, let attempt = policy?.beginAuthentication() else { return }
    let expected = epoch
    unlock = Unlock(epoch: expected, attempt: attempt)
    setPhase(.authenticating)
    guard epoch == expected, unlock?.epoch == expected, phase == .authenticating else {
      return
    }
    guard active else {
      unlock = nil
      policy?.cancelAuthentication()
      setPhase(.locked)
      return
    }
    authentication.authenticate { [weak self] result in
      guard let self, self.unlock?.epoch == expected, self.epoch == expected else { return }
      self.unlock?.result = result
      if self.active { self.completeUnlock() }
    }
  }

  func retryPreparation() async {
    guard phase == .blocked else { return }
    if preferences == nil {
      setPhase(.bootstrapping)
      await bootstrap()
      return
    }
    guard policy?.canAccess == true else { return }
    await prepareContent()
  }

  private func completeUnlock() {
    guard let pending = unlock, pending.epoch == epoch, active,
      let result = pending.result
    else { return }
    unlock = nil
    let succeeded: Bool
    if case .success = result { succeeded = true } else { succeeded = false }
    guard policy?.finishAuthentication(pending.attempt, succeeded: succeeded) == true else {
      setPhase(.locked)
      return
    }
    setPhase(.locked)
    let expected = pending.epoch
    readmission = Task { @MainActor [weak self] in
      guard let self, self.epoch == expected, self.active,
        self.phase == .locked, self.policy?.canAccess == true
      else { return }
      await self.prepareContent()
    }
  }

  private func seal() {
    // Close before any synchronous observer, native cancellation callback or owner publication.
    phase = .locked
    epoch = UUID()
    unlock = nil
    authentication.cancel()
    let previous = retiring
    let next = owner?.sealForAppLock()
    retiring = Task { @MainActor in
      await previous?.value
      await next?.value
    }
    notification.toggle()
  }

  private func prepareContent() async {
    guard let owner, let preferences, policy?.canAccess == true, protectedDataAvailable else {
      setPhase(.blocked)
      return
    }
    let target = epoch
    setPhase(.draining)
    do {
      await retiring?.value
      guard epoch == target, policy?.canAccess == true, protectedDataAvailable else {
        throw AppLockAccessError.unavailable
      }
      guard try settings.read() == preferences else { throw AppLockAccessError.recoveryRequired }
      setPhase(.preparing)
      let preparation = Preparation(epoch: target)
      try owner.prepareForAppLock(preparation: preparation)
      try requirePreparation(preparation)
      setPhase(.ready)
      let admission = try captureAdmission()
      try owner.publishForAppLock(admission: admission)
      await owner.browseAfterAppLock(admission: admission)
    } catch {
      if epoch == target { block() }
    }
  }

  private func setPhase(_ phase: Phase) {
    self.phase = phase
    notification.toggle()
  }

  private func block() {
    seal()
    setPhase(.blocked)
    owner?.reportAppLockPreparationFailure()
  }
}
