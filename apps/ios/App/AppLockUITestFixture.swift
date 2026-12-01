#if DEBUG
  import Foundation
  import RaiunCore
  import UIKit

  /// DEV-LIMIT(IOS-017): Paired private UI fixture; authentication results still require bootstrap.
  @MainActor
  final class AppLockUITestFixture {
    static let flag = "--ui-app-lock"
    static let marker = "RaiunAppLockUITestFixture-v1"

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
    private(set) var accountReads = 0
    private(set) var authenticationEvaluations = 0
    private(set) var authenticationContexts = 0

    static func hasRequest(in arguments: [String]) -> Bool {
      arguments.contains { $0.hasPrefix(flag) }
    }

    static func request(in arguments: [String]) -> Request {
      guard hasRequest(in: arguments) else { return .absent }
      guard arguments.filter({ $0 == flag }).count == 1,
        arguments.filter({ $0 == "--ui-testing" }).count == 1,
        let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1),
        let mode = Mode(rawValue: arguments[index + 1]),
        arguments.filter({ $0.hasPrefix("--ui-") }).allSatisfy({
          [flag, "--ui-testing", "--ui-theme"].contains($0)
        })
      else { return .refused }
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
          let fixture = try AppLockUITestFixture(mode: mode)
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

    private init(mode: Mode) throws {
      let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("\(Self.marker)-\(UUID().uuidString)", isDirectory: true)
      let settings = AppLockPreferencesStore(
        testRoot: root.appendingPathComponent("settings", isDirectory: true),
        protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
      self.mode = mode
      self.root = root
      self.settings = settings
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
