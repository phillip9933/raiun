import Foundation

enum AppLockSettingsChangeError: Error, Equatable, Sendable {
  case cancelled, unavailable, changed, uncertainWrite
}

/// Canonical file operations only. The controller owns authorization and admission.
struct AppLockSettingsTransaction: Equatable, Sendable {
  enum Readback: Equatable, Sendable { case prior, proposal, other, unavailable }
  enum Outcome: Sendable {
    case verified(AppLockPreferences)
    case unresolved(AppLockSettingsChangeError, Readback)
  }

  let prior: AppLockPreferences
  let proposed: AppLockPreferences

  private func classify(_ observed: AppLockPreferences?) -> Readback {
    guard let observed else { return .unavailable }
    if observed == prior { return .prior }
    return observed == proposed ? .proposal : .other
  }

  @MainActor
  func writeOnce(using store: AppLockPreferencesStore) -> Outcome {
    let original: AppLockPreferences
    do { original = try store.read() } catch { return .unresolved(.unavailable, .unavailable) }
    guard original == prior else { return .unresolved(.changed, classify(original)) }
    do {
      try store.write(proposed)
    } catch {
      // Replacement may precede failure. Observation never converts that error to success.
      return .unresolved(.uncertainWrite, classify(try? store.read()))
    }
    do {
      let observed = try store.read()
      guard observed == proposed else { return .unresolved(.uncertainWrite, classify(observed)) }
      return .verified(observed)
    } catch { return .unresolved(.uncertainWrite, .unavailable) }
  }

  @MainActor
  func reconcile(using store: AppLockPreferencesStore) -> Outcome {
    do {
      let observed = try store.read()
      guard observed == prior || observed == proposed else {
        return .unresolved(.changed, .other)
      }
      return .verified(observed)
    } catch { return .unresolved(.unavailable, .unavailable) }
  }
}
