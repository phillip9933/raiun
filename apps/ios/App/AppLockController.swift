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
    let id = UUID()
    let epoch: UUID
    let origin: AppLockSceneState.ID
    let attempt: AppLockPolicy.AuthenticationAttempt
    var result: Result<Void, DeviceAuthenticationError>?
  }

  private struct ContentPreparation: Equatable {
    let id = UUID()
    let epoch: UUID
    let eligibility: UUID
  }

  private(set) var phase = Phase.bootstrapping
  private(set) var authenticationError: DeviceAuthenticationError?
  private var policy: AppLockPolicy?
  private var preferences: AppLockPreferences?
  private var epoch = UUID()
  private var scenes = AppLockSceneState()
  private var eligibility = UUID()
  private var contentPreparation: ContentPreparation?
  private var active: Bool { scenes.aggregate == .active }
  private var protectedDataAvailable = false
  private var receivedProtectedDataEvent = false
  private var unlock: Unlock?
  private var retiring: Task<Void, Never>?
  private var readmission: (id: UUID, task: Task<Void, Never>)?
  private weak var owner: AppStore?
  private let settings: AppLockPreferencesStore
  private let authentication: DeviceAuthentication
  #if DEBUG
    // DEV-LIMIT(IOS-015): Hosted fixture configuration has no Release entry point.
    static let testMarker = "RaiunAppLockControllerHostedFixture-v1"
    private var hostedFixture = false
    private let testProtectedDataAvailable: Bool?

    init(
      testSettings: AppLockPreferencesStore, authentication: DeviceAuthentication,
      protectedDataAvailable: Bool = true
    ) {
      settings = testSettings
      self.authentication = authentication
      testProtectedDataAvailable = protectedDataAvailable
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

    func waitForReadmission() async {
      while let pending = readmission {
        await pending.task.value
        if readmission?.id == pending.id { return }
      }
    }
  #endif

  init() {
    settings = AppLockPreferencesStore()
    authentication = DeviceAuthentication()
    #if DEBUG
      testProtectedDataAvailable = nil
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
      if !receivedProtectedDataEvent {
        protectedDataAvailable = UIApplication.shared.isProtectedDataAvailable
        #if DEBUG
          if let testProtectedDataAvailable {
            protectedDataAvailable = testProtectedDataAvailable
          }
        #endif
      }
      policy?.setProtectedDataAvailable(protectedDataAvailable)
      if active { policy?.becameActive(at: ProcessInfo.processInfo.systemUptime) }
      guard !saved.enabled else {
        setPhase(.locked)
        return
      }
      guard !Task.isCancelled else {
        block()
        return
      }
      guard protectedDataAvailable else {
        setPhase(.locked)
        return
      }
      await schedulePreparation()?.value
    } catch {
      block()
    }
  }

  /// Synchronous inputs only; attaching native scene observers is a separate integration.
  func registerScene(
    state: AppLockSceneState.Activation, at time: TimeInterval
  ) -> AppLockSceneState.ID {
    let previous = scenes.aggregate
    let id = scenes.register(state)
    applySceneChange(from: previous, at: time)
    return id
  }

  func sceneChanged(
    _ id: AppLockSceneState.ID, to state: AppLockSceneState.Activation, at time: TimeInterval
  ) {
    let previous = scenes.aggregate
    guard scenes.update(id, to: state) else { return }
    applySceneChange(from: previous, at: time)
  }

  func unregisterScene(_ id: AppLockSceneState.ID, at time: TimeInterval) {
    let previous = scenes.aggregate
    guard scenes.remove(id) else { return }
    applySceneChange(from: previous, at: time)
  }

  private func applySceneChange(
    from previous: AppLockSceneState.Activation, at time: TimeInterval
  ) {
    let event = scenes.revision
    let aggregate = scenes.aggregate
    var target = epoch
    if aggregate != previous {
      eligibility = UUID()
      switch aggregate {
      case .active: policy?.becameActive(at: time)
      case .inactive: policy?.becameInactive()
      case .background: policy?.enteredBackground(at: time)
      }
      // Revoke provisional ready permits; ordinary committed inactivity retains policy grace.
      if contentPreparation != nil || (aggregate == .background && policy?.enabled == true)
        || (phase == .ready && policy?.enabled == true && policy?.canAccess == false
          && aggregate == .active)
      {
        target = seal()
      }
    }
    guard epoch == target, scenes.revision == event else { return }
    if let pending = unlock,
      scenes.state(of: pending.origin) == nil || scenes.state(of: pending.origin) == .background
    {
      cancelUnlock()
    }
    guard epoch == target, scenes.revision == event else { return }
    completeUnlock()
    guard epoch == target, scenes.revision == event else { return }
    if active, phase == .locked { schedulePreparation() }
    notification.toggle()
  }

  func protectedDataChanged(_ available: Bool) {
    receivedProtectedDataEvent = true
    guard available != protectedDataAvailable else { return }
    protectedDataAvailable = available
    eligibility = UUID()
    policy?.setProtectedDataAvailable(available)
    guard policy != nil else {
      notification.toggle()
      return
    }
    if !available {
      seal()
    } else {
      if active, preferences?.enabled == false, phase == .locked { schedulePreparation() }
      notification.toggle()
    }
  }

  func lock() {
    guard policy != nil else {
      block()
      return
    }
    policy?.lock()
    seal()
  }

  func requestUnlock(from origin: AppLockSceneState.ID) {
    guard scenes.state(of: origin) == .active, phase == .locked,
      let attempt = policy?.beginAuthentication()
    else { return }
    let expected = epoch
    let expectedEligibility = eligibility
    let pending = Unlock(epoch: expected, origin: origin, attempt: attempt)
    authenticationError = nil
    unlock = pending
    setPhase(.authenticating)
    guard epoch == expected, unlock?.id == pending.id, phase == .authenticating else {
      return
    }
    guard eligibility == expectedEligibility, scenes.state(of: origin) == .active else {
      cancelUnlock()
      return
    }
    authentication.authenticate { [weak self] result in
      guard let self, self.unlock?.id == pending.id, self.epoch == expected else { return }
      self.unlock?.result = result
      self.completeUnlock()
    }
  }

  private func cancelUnlock() {
    guard unlock != nil else { return }
    unlock = nil
    policy?.cancelAuthentication()
    authenticationError = nil
    phase = .locked
    let target = epoch
    authentication.cancel()
    if epoch == target { notification.toggle() }
  }

  func retryPreparation() async {
    guard phase == .blocked else { return }
    if preferences == nil {
      setPhase(.bootstrapping)
      await bootstrap()
      return
    }
    guard policy?.canAccess == true else { return }
    await schedulePreparation()?.value
  }

  private func completeUnlock() {
    guard let pending = unlock, pending.epoch == epoch, active,
      scenes.state(of: pending.origin) == .active,
      let result = pending.result
    else { return }
    unlock = nil
    let succeeded: Bool
    if case .success = result { succeeded = true } else { succeeded = false }
    guard policy?.finishAuthentication(pending.attempt, succeeded: succeeded) == true else {
      if case .failure(let error) = result { authenticationError = error }
      setPhase(.locked)
      return
    }
    let expectedEligibility = eligibility
    setPhase(.locked)
    guard epoch == pending.epoch, eligibility == expectedEligibility,
      scenes.state(of: pending.origin) == .active, phase == .locked
    else { return }
    schedulePreparation()
  }

  @discardableResult
  private func seal(blocked: Bool = false) -> UUID {
    // Close before any synchronous observer, native cancellation callback or owner publication.
    phase = blocked ? .blocked : .locked
    let target = UUID()
    epoch = target
    eligibility = UUID()
    contentPreparation = nil
    unlock = nil
    policy?.cancelAuthentication()
    authenticationError = nil
    authentication.cancel()
    let previous = retiring
    let next = owner?.sealForAppLock()
    // An owner publication can synchronously seal again. Retain its join as well.
    let reentrant = retiring
    retiring = Task { @MainActor in
      await previous?.value
      await reentrant?.value
      await next?.value
    }
    if epoch == target { notification.toggle() }
    return target
  }

  @discardableResult
  private func schedulePreparation() -> Task<Void, Never>? {
    guard policy?.canAccess == true, protectedDataAvailable, !Task.isCancelled,
      phase != .ready, phase != .authenticating
    else { return nil }
    if contentPreparation != nil { return readmission?.task }
    let target = ContentPreparation(epoch: epoch, eligibility: eligibility)
    contentPreparation = target
    let task = Task { @MainActor [weak self] in
      guard let self, self.preparationIsCurrent(target) else { return }
      await self.prepareContent(target)
    }
    readmission = (target.id, task)
    return task
  }

  private func preparationIsCurrent(_ target: ContentPreparation) -> Bool {
    contentPreparation == target && epoch == target.epoch && eligibility == target.eligibility
      && policy?.canAccess == true && protectedDataAvailable && !Task.isCancelled
  }

  private func prepareContent(_ target: ContentPreparation) async {
    guard preparationIsCurrent(target), let owner, let preferences else { return }
    defer {
      if contentPreparation == target { contentPreparation = nil }
    }
    setPhase(.draining)
    do {
      await retiring?.value
      guard preparationIsCurrent(target) else { return }
      guard try settings.read() == preferences else { throw AppLockAccessError.recoveryRequired }
      setPhase(.preparing)
      guard preparationIsCurrent(target) else { return }
      let preparation = Preparation(epoch: target.epoch)
      try owner.prepareForAppLock(preparation: preparation)
      try requirePreparation(preparation)
      guard preparationIsCurrent(target) else { return }
      setPhase(.ready)
      guard preparationIsCurrent(target) else { return }
      let admission = try captureAdmission()
      try owner.publishForAppLock(admission: admission)
      guard preparationIsCurrent(target) else { return }
      contentPreparation = nil
      await owner.browseAfterAppLock(admission: admission)
    } catch {
      if preparationIsCurrent(target) { block() }
    }
  }

  private func setPhase(_ phase: Phase) {
    self.phase = phase
    notification.toggle()
  }

  private func block() {
    let target = seal(blocked: true)
    if epoch == target, phase == .blocked { owner?.reportAppLockPreparationFailure() }
  }
}
