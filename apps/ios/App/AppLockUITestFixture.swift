#if DEBUG
  import Foundation
  import OSLog
  import RaiunCore
  import UIKit

  /// DEV-LIMIT(IOS-017): Paired private UI fixture; authentication results still require bootstrap.
  @MainActor
  final class AppLockUITestFixture {
    static let flag = "--ui-app-lock"
    static let marker = "RaiunAppLockUITestFixture-v1"
    static let coverFlag = "--ui-observe-app-lock-cover"
    static let coverMarker = "RaiunAppLockCoverObservation-v2"
    private static let coverLogger = Logger(
      subsystem: "app.raiun.AppLockCoverObservation", category: "synthetic")

    enum CoverReason: String, CaseIterable {
      case admitted, disposed
      case windowOwner = "window-owner"
      case epochChanged = "epoch-changed"
      case sceneInactive = "scene-inactive"
      case readiness, retirement
      case presentationCurrent = "presentation-current"
      case finalCurrent = "final-current"
      case modalRootMissing = "modal-root-missing"
      case modalUnavailable = "modal-unavailable"
      case modalPending = "modal-pending"
      case modalTransition = "modal-transition"
      case modalCompletion = "modal-completion"
      case partialRoot = "partial-root"
      case noModalRoot = "no-modal-root"
    }

    enum Mode: String, CaseIterable, Equatable {
      case enabledSuccess = "enabled-success"
      case enabledCancelThenSuccess = "enabled-cancel-then-success"
      case disabled
    }

    enum Request: Equatable {
      case absent, refused
      case admitted(Mode)
    }

    let mode: Mode
    let root: URL
    let settings: AppLockPreferencesStore
    let observesCover: Bool
    private struct CoverKey: Hashable {
      let reason: CoverReason
      let stage: AppLockModalVisibility.RejectionStage?
    }
    private var coverObservations: Set<CoverKey> = []
    private(set) var accountReads = 0
    private(set) var authenticationEvaluations = 0
    private(set) var authenticationContexts = 0

    static func hasRequest(in arguments: [String]) -> Bool {
      arguments.contains { $0.hasPrefix(flag) || $0.hasPrefix(coverFlag) }
    }

    static func request(in arguments: [String]) -> Request {
      guard hasRequest(in: arguments) else { return .absent }
      guard arguments.filter({ $0 == flag }).count == 1,
        arguments.filter({ $0 == "--ui-testing" }).count == 1,
        let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1),
        let mode = Mode(rawValue: arguments[index + 1]),
        arguments.filter({ $0.hasPrefix("--ui-") }).allSatisfy({
          [flag, coverFlag, "--ui-testing", "--ui-theme"].contains($0)
        })
      else { return .refused }
      let observations = arguments.filter { $0 == coverFlag }.count
      guard observations <= 1, observations == 0 || mode == .enabledSuccess else { return .refused }
      let themes = arguments.indices.filter { arguments[$0] == "--ui-theme" }
      guard themes.count <= 1 else { return .refused }
      if let theme = themes.first {
        guard arguments.indices.contains(theme + 1),
          ["light", "dark"].contains(arguments[theme + 1])
        else { return .refused }
      }
      return .admitted(mode)
    }

    static func makeRequestedStore(arguments: [String] = ProcessInfo.processInfo.arguments)
      -> AppStore?
    {
      switch request(in: arguments) {
      case .absent: return nil
      case .refused: return AppStore.refusingAppLockUITestFixture()
      case .admitted(let mode):
        do {
          let fixture = try AppLockUITestFixture(
            mode: mode, observesCover: arguments.contains(coverFlag))
          let access = AppLockController(
            testSettings: fixture.settings,
            authentication: DeviceAuthentication(testDriver: { fixture.authenticationDriver() }),
            protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
          let files = fixture.root.appendingPathComponent("files", isDirectory: true)
          try FileManager.default.createDirectory(
            at: files, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
          return AppStore(
            testLibrary: FileLibrary(access: access, storageRoot: files),
            testAccounts: {
              fixture.accountReads += 1
              return [UITestFiles.account]
            }, appLockUITestFixture: fixture)
        } catch {
          // A failed private fixture never falls through to ordinary adoption or saved accounts.
          return AppStore.refusingAppLockUITestFixture()
        }
      }
    }

    private init(mode: Mode, observesCover: Bool) throws {
      let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("\(Self.marker)-\(UUID().uuidString)", isDirectory: true)
      let settings = AppLockPreferencesStore(
        testRoot: root.appendingPathComponent("settings", isDirectory: true),
        protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
      self.mode = mode
      self.root = root
      self.settings = settings
      self.observesCover = observesCover
      try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
      var owned = root
      var attributes = URLResourceValues()
      attributes.isExcludedFromBackup = true
      try owned.setResourceValues(attributes)
      try settings.write(
        AppLockPreferences(enabled: mode != .disabled, backgroundDelay: .immediate))
    }

    /// DEV-LIMIT(IOS-017): Fixed synthetic facts only; reserve before reading any view state.
    @discardableResult
    func observeCover(
      _ reason: CoverReason, stage: AppLockModalVisibility.RejectionStage? = nil,
      phase: AppLockController.Phase, facts: () -> [Bool]
    ) -> Bool {
      let key = CoverKey(reason: reason, stage: stage)
      guard observesCover, (reason == .modalUnavailable) == (stage != nil),
        coverObservations.count < 16, coverObservations.insert(key).inserted
      else {
        return false
      }
      let values = facts()
      guard values.count == 17 else { return false }
      let name: String
      switch phase {
      case .bootstrapping: name = "bootstrapping"
      case .locked: name = "locked"
      case .authenticating: name = "authenticating"
      case .draining: name = "draining"
      case .preparing: name = "preparing"
      case .ready: name = "ready"
      case .blocked: name = "blocked"
      }
      let flags = values.map { $0 ? "1" : "0" }.joined(separator: ",")
      let stageName = stage?.rawValue ?? "none"
      Self.coverLogger.notice(
        "\(Self.coverMarker, privacy: .public) reason=\(reason.rawValue, privacy: .public) stage=\(stageName, privacy: .public) phase=\(name, privacy: .public) flags=\(flags, privacy: .public)"
      )
      return true
    }

    private func authenticationDriver() -> DeviceAuthenticationTestDriver {
      authenticationContexts += 1
      return DeviceAuthenticationTestDriver(
        canEvaluate: { $0 == .deviceOwnerAuthentication ? nil : .unavailable },
        evaluate: { [self] _, _, reply in
          authenticationEvaluations += 1
          let cancelled = mode == .enabledCancelThenSuccess && authenticationEvaluations == 1
          reply(cancelled ? .failure(.cancelled) : .success(()))
        }, invalidate: {})
    }
  }
#endif
