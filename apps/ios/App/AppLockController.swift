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

  private enum AuthenticationPurpose: Sendable {
    case unlock(AppLockPolicy.AuthenticationAttempt)
    case changeSettings(AppLockSettingsTransaction)
    case reconcileSettings(AppLockSettingsTransaction)

    var transaction: AppLockSettingsTransaction? {
      switch self {
      case .unlock: nil
      case .changeSettings(let value), .reconcileSettings(let value): value
      }
    }
  }

  private struct SettingsCommit: Equatable, Sendable {
    let id: UUID
    let origin: AppLockSceneState.ID
    let transaction: AppLockSettingsTransaction
    let reconciliation: Bool
    var epoch: UUID
    var eligibility: UUID
  }

  private struct SettingsOperation: Sendable {
    let id: UUID
    let origin: AppLockSceneState.ID
    let transaction: AppLockSettingsTransaction
    let task: Task<Void, Never>
  }

  private struct AuthenticationRequest: Sendable {
    let id = UUID()
    let epoch: UUID
    let origin: AppLockSceneState.ID
    let purpose: AuthenticationPurpose
    var result: Result<Void, DeviceAuthenticationError>?
  }

  private struct ContentPreparation: Equatable {
    let id = UUID()
    let epoch: UUID
    let eligibility: UUID
    let settingsPublication: SettingsCommit?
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
  private var pendingAuthentication: AuthenticationRequest?
  private var unresolvedSettings: AppLockSettingsTransaction?
  private var settingsCommit: SettingsCommit?
  private var settingsTask: SettingsOperation?
  private(set) var settingsChangeError: AppLockSettingsChangeError?
  private(set) var settingsReadback: AppLockSettingsTransaction.Readback?
  private(set) var lastSettingsWriteError: AppLockSettingsChangeError?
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
      while let operation = settingsTask {
        await operation.task.value
        if settingsTask?.id == operation.id { break }
      }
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

  /// Presentation invalidation only; this identity is never an access permit.
  var presentationIdentity: UUID { epoch }
  var isWaitingForProtectedData: Bool { preferences != nil && !protectedDataAvailable }

  var contentIsReady: Bool {
    unresolvedSettings == nil && phase == .ready && policy?.canAccess == true
      && settingsPublicationIsCurrent(contentPreparation?.settingsPublication)
  }

  var confirmedSettings: AppLockPreferences? {
    unresolvedSettings == nil ? preferences : nil
  }

  var settingsAreUnresolved: Bool { unresolvedSettings != nil }
  var settingsChangeInProgress: Bool {
    pendingAuthentication?.purpose.transaction != nil || settingsTask != nil
      || settingsCommit != nil
  }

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
    guard unresolvedSettings == nil, phase == .preparing, preparation.epoch == epoch,
      settingsPublicationIsCurrent(contentPreparation?.settingsPublication),
      policy?.canAccess == true, protectedDataAvailable
    else { throw AppLockAccessError.unavailable }
  }

  func bootstrap() async {
    guard unresolvedSettings == nil, phase == .bootstrapping else { return }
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

  func sceneIsActive(_ scene: AppLockSceneState.ID) -> Bool {
    scenes.state(of: scene) == .active
  }

  func activeSceneRevision(_ scene: AppLockSceneState.ID) -> UUID? {
    sceneIsActive(scene) ? scenes.revision : nil
  }

  func ownerSceneRevision(_ scene: AppLockSceneState.ID) -> UUID? {
    scenes.activeRevision(of: scene)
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
    if state != .active { owner?.folderBackupRuns.stopSync(in: id) }
    if state == .background { owner?.cloudNoteRecovery.clear(scene: id) }
    applySceneChange(from: previous, at: time)
  }

  func unregisterScene(_ id: AppLockSceneState.ID, at time: TimeInterval) {
    let previous = scenes.aggregate
    guard scenes.remove(id) else { return }
    owner?.folderBackupRuns.stopSync(in: id)
    owner?.cloudNoteRecovery.clear(scene: id)
    applySceneChange(from: previous, at: time)
  }

  private func applySceneChange(
    from previous: AppLockSceneState.Activation, at time: TimeInterval
  ) {
    let event = scenes.revision
    let aggregate = scenes.aggregate
    if previous == .background && aggregate != .background {
      owner?.folderBackupRuns.stopBackgroundSync()
    }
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
    if let commit = settingsCommit ?? contentPreparation?.settingsPublication,
      commit.eligibility != eligibility || scenes.state(of: commit.origin) != .active
    {
      unresolvedSettings = commit.transaction
      settingsChangeError = .cancelled
      seal(blocked: true)
      return
    }
    if let pending = pendingAuthentication,
      scenes.state(of: pending.origin) == nil || scenes.state(of: pending.origin) == .background
    {
      cancelAuthenticationRequest()
    }
    guard epoch == target, scenes.revision == event else { return }
    completeAuthenticationRequest()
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
    guard unresolvedSettings == nil, pendingAuthentication == nil, settingsTask == nil,
      scenes.state(of: origin) == .active, phase == .locked,
      let attempt = policy?.beginAuthentication()
    else { return }
    let expected = epoch
    let expectedEligibility = eligibility
    let pending = AuthenticationRequest(epoch: expected, origin: origin, purpose: .unlock(attempt))
    authenticationError = nil
    pendingAuthentication = pending
    setPhase(.authenticating)
    guard epoch == expected, pendingAuthentication?.id == pending.id, phase == .authenticating
    else {
      return
    }
    guard eligibility == expectedEligibility, scenes.state(of: origin) == .active else {
      cancelAuthenticationRequest()
      return
    }
    authentication.authenticate { [weak self] result in
      guard let self, self.pendingAuthentication?.id == pending.id, self.epoch == expected
      else { return }
      self.pendingAuthentication?.result = result
      self.completeAuthenticationRequest()
    }
  }

  @discardableResult
  func requestSettingsChange(
    to proposed: AppLockPreferences, from origin: AppLockSceneState.ID
  ) -> UUID? {
    guard contentIsReady, unresolvedSettings == nil, !settingsChangeInProgress,
      pendingAuthentication == nil, protectedDataAvailable, !Task.isCancelled,
      scenes.state(of: origin) == .active, let prior = preferences
    else { return nil }
    let transaction = AppLockSettingsTransaction(prior: prior, proposed: proposed)
    do {
      guard try settings.read() == prior else {
        unresolvedSettings = transaction
        settingsChangeError = .changed
        block()
        return nil
      }
    } catch {
      unresolvedSettings = transaction
      settingsChangeError = .unavailable
      block()
      return nil
    }
    guard proposed != prior else { return nil }
    guard proposed.enabled || prior.backgroundDelay == proposed.backgroundDelay
    else { return nil }
    settingsChangeError = nil
    settingsReadback = nil
    return requestSettingsAuthentication(.changeSettings(transaction), from: origin)
  }

  @discardableResult
  func requestSettingsReconciliation(from origin: AppLockSceneState.ID) -> UUID? {
    guard phase == .blocked, let transaction = unresolvedSettings,
      !settingsChangeInProgress, pendingAuthentication == nil,
      protectedDataAvailable, !Task.isCancelled, scenes.state(of: origin) == .active
    else { return nil }
    return requestSettingsAuthentication(.reconcileSettings(transaction), from: origin)
  }

  func cancelSettingsChange(_ id: UUID, from origin: AppLockSceneState.ID) {
    if let pending = pendingAuthentication, pending.id == id, pending.origin == origin,
      pending.purpose.transaction != nil
    {
      settingsChangeError = .cancelled
      cancelAuthenticationRequest()
    } else if let commit = settingsCommit, commit.id == id, commit.origin == origin {
      settingsChangeError = .cancelled
      seal(blocked: true)
    } else if let operation = settingsTask, operation.id == id, operation.origin == origin,
      contentPreparation?.settingsPublication?.id == id
    {
      // A committed file is not rolled back if cancellation arrives during preparation.
      unresolvedSettings = operation.transaction
      settingsChangeError = .cancelled
      seal(blocked: true)
    }
  }

  private func requestSettingsAuthentication(
    _ purpose: AuthenticationPurpose, from origin: AppLockSceneState.ID
  ) -> UUID? {
    let pending = AuthenticationRequest(epoch: epoch, origin: origin, purpose: purpose)
    let expectedEligibility = eligibility
    authenticationError = nil
    pendingAuthentication = pending
    notification.toggle()
    guard pendingAuthentication?.id == pending.id, epoch == pending.epoch else { return nil }
    guard eligibility == expectedEligibility, protectedDataAvailable,
      scenes.state(of: origin) == .active, !Task.isCancelled
    else {
      cancelAuthenticationRequest()
      return nil
    }
    authentication.authenticate { [weak self] result in
      guard let self, self.pendingAuthentication?.id == pending.id,
        self.epoch == pending.epoch
      else { return }
      self.pendingAuthentication?.result = result
      self.completeAuthenticationRequest()
    }
    return pending.id
  }

  private func cancelAuthenticationRequest() {
    guard let pending = pendingAuthentication else { return }
    pendingAuthentication = nil
    policy?.cancelAuthentication()
    authenticationError = nil
    if pending.purpose.transaction == nil { phase = .locked }
    if unresolvedSettings != nil { phase = .blocked }
    let target = epoch
    authentication.cancel()
    if epoch == target { notification.toggle() }
  }

  func retryPreparation() async {
    guard unresolvedSettings == nil, pendingAuthentication == nil, settingsTask == nil,
      phase == .blocked
    else { return }
    if preferences == nil {
      setPhase(.bootstrapping)
      await bootstrap()
      return
    }
    guard policy?.canAccess == true else { return }
    await schedulePreparation()?.value
  }

  private func completeAuthenticationRequest() {
    guard let pending = pendingAuthentication, pending.epoch == epoch, active,
      scenes.state(of: pending.origin) == .active, protectedDataAvailable,
      let result = pending.result
    else { return }
    switch pending.purpose {
    case .changeSettings, .reconcileSettings:
      if case .failure(let error) = result {
        pendingAuthentication = nil
        authenticationError = error
        notification.toggle()
      } else {
        beginSettingsCommit(pending)
      }
    case .unlock(let attempt):
      pendingAuthentication = nil
      let succeeded: Bool
      if case .success = result { succeeded = true } else { succeeded = false }
      guard policy?.finishAuthentication(attempt, succeeded: succeeded) == true else {
        SavedShortcutRequest.cancel()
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
  }

  private func beginSettingsCommit(_ pending: AuthenticationRequest) {
    guard !Task.isCancelled else {
      cancelAuthenticationRequest()
      return
    }
    guard let transaction = pending.purpose.transaction, settingsTask == nil else { return }
    let reconciliation: Bool
    switch pending.purpose {
    case .unlock: return
    case .changeSettings:
      guard phase == .ready, unresolvedSettings == nil, preferences == transaction.prior
      else { return }
      reconciliation = false
    case .reconcileSettings:
      guard phase == .blocked, unresolvedSettings == transaction else { return }
      reconciliation = true
    }
    pendingAuthentication = nil
    unresolvedSettings = transaction
    settingsCommit = SettingsCommit(
      id: pending.id, origin: pending.origin, transaction: transaction,
      reconciliation: reconciliation, epoch: epoch, eligibility: eligibility)
    let target = seal(blocked: true, retainingSettingsRequest: pending.id)
    guard let commit = settingsCommit, commit.epoch == target,
      settingsCommitIsCurrent(commit)
    else {
      abandonSettingsCommit(pending.id)
      return
    }
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.settingsCommit?.id == commit.id {
          self.settingsChangeError = .cancelled
          self.seal(blocked: true)
        }
        if self.settingsTask?.id == commit.id {
          self.settingsTask = nil
          self.notification.toggle()
        }
      }
      guard self.settingsCommitIsCurrent(commit) else { return }
      self.setPhase(.draining)
      guard self.settingsCommitIsCurrent(commit) else { return }
      await self.retiring?.value
      guard self.settingsCommitIsCurrent(commit) else { return }
      let outcome =
        commit.reconciliation
        ? transaction.reconcile(using: self.settings)
        : transaction.writeOnce(using: self.settings)
      switch outcome {
      case .unresolved(let error, let observed):
        self.settingsChangeError = error
        self.settingsReadback = observed
        if error == .uncertainWrite { self.lastSettingsWriteError = error }
        self.seal(blocked: true)
      case .verified(let saved):
        await self.installSettings(saved, for: commit)
      }
    }
    settingsTask = SettingsOperation(
      id: commit.id, origin: commit.origin, transaction: transaction, task: task)
  }

  private func settingsCommitIsCurrent(_ commit: SettingsCommit) -> Bool {
    settingsCommit?.id == commit.id && epoch == commit.epoch
      && eligibility == commit.eligibility && unresolvedSettings == commit.transaction
      && scenes.state(of: commit.origin) == .active && protectedDataAvailable
      && !Task.isCancelled && (phase == .blocked || phase == .draining)
  }

  private func abandonSettingsCommit(_ id: UUID) {
    guard settingsCommit?.id == id else { return }
    settingsChangeError = .cancelled
    seal(blocked: true)
  }

  private func installSettings(_ saved: AppLockPreferences, for commit: SettingsCommit) async {
    guard settingsCommitIsCurrent(commit) else { return }
    var replacement = AppLockPolicy(enabled: saved.enabled, backgroundDelay: saved.backgroundDelay)
    replacement.setProtectedDataAvailable(protectedDataAvailable)
    replacement.becameActive(at: ProcessInfo.processInfo.systemUptime)
    if saved.enabled {
      // Consume this current native result for the new policy, never an old session grant.
      guard let attempt = replacement.beginAuthentication(),
        replacement.finishAuthentication(attempt, succeeded: true)
      else { return }
    }
    guard settingsCommitIsCurrent(commit), replacement.canAccess else { return }
    preferences = saved
    policy = replacement
    settingsCommit = nil
    unresolvedSettings = nil
    settingsChangeError = nil
    authenticationError = nil
    phase = .locked
    guard let preparation = schedulePreparation(settingsPublication: commit) else {
      unresolvedSettings = commit.transaction
      settingsChangeError = .unavailable
      seal(blocked: true)
      return
    }
    await preparation.value
  }

  @discardableResult
  private func seal(
    blocked: Bool = false, retainingSettingsRequest: UUID? = nil
  ) -> UUID {
    // A verified write stays saved; revoked publication must require fresh reconciliation.
    if let publication = contentPreparation?.settingsPublication {
      unresolvedSettings = publication.transaction
      if settingsChangeError == nil { settingsChangeError = .cancelled }
    }
    // Close before any synchronous observer, native cancellation callback or owner publication.
    phase = blocked || unresolvedSettings != nil ? .blocked : .locked
    let target = UUID()
    epoch = target
    eligibility = UUID()
    if let retainingSettingsRequest, settingsCommit?.id == retainingSettingsRequest {
      // Only the current fresh-auth settings transition retains this one commit identity.
      settingsCommit?.epoch = target
      settingsCommit?.eligibility = eligibility
    } else {
      settingsCommit = nil
      settingsTask?.task.cancel()
    }
    contentPreparation = nil
    pendingAuthentication = nil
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
  private func schedulePreparation(
    settingsPublication: SettingsCommit? = nil
  ) -> Task<Void, Never>? {
    guard unresolvedSettings == nil, settingsCommit == nil, pendingAuthentication == nil,
      policy?.canAccess == true, protectedDataAvailable, !Task.isCancelled,
      phase != .ready, phase != .authenticating
    else { return nil }
    guard settingsPublicationIsCurrent(settingsPublication) else { return nil }
    if contentPreparation != nil { return readmission?.task }
    let target = ContentPreparation(
      epoch: epoch, eligibility: eligibility, settingsPublication: settingsPublication)
    contentPreparation = target
    let task = Task { @MainActor [weak self] in
      guard let self, self.preparationIsCurrent(target) else { return }
      await self.prepareContent(target)
    }
    readmission = (target.id, task)
    return task
  }

  private func preparationIsCurrent(_ target: ContentPreparation) -> Bool {
    unresolvedSettings == nil && contentPreparation == target
      && epoch == target.epoch && eligibility == target.eligibility
      && settingsPublicationIsCurrent(target.settingsPublication)
      && policy?.canAccess == true && protectedDataAvailable && !Task.isCancelled
  }

  private func settingsPublicationIsCurrent(_ publication: SettingsCommit?) -> Bool {
    guard let publication else { return true }
    return settingsTask?.id == publication.id && epoch == publication.epoch
      && eligibility == publication.eligibility && scenes.state(of: publication.origin) == .active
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
