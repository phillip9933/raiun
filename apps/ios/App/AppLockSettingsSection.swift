import RaiunCore
import SwiftUI

struct AppLockSettingsActions: Sendable {
  let request: @MainActor @Sendable (AppLockPreferences) -> UUID?
  let cancel: @MainActor @Sendable (UUID) -> Void
}

private struct AppLockSettingsActionsKey: EnvironmentKey {
  static let defaultValue: AppLockSettingsActions? = nil
}

private struct RaiunSceneIDKey: EnvironmentKey {
  static let defaultValue: AppLockSceneState.ID? = nil
}

extension EnvironmentValues {
  var appLockSettingsActions: AppLockSettingsActions? {
    get { self[AppLockSettingsActionsKey.self] }
    set { self[AppLockSettingsActionsKey.self] = newValue }
  }

  var raiunSceneID: AppLockSceneState.ID? {
    get { self[RaiunSceneIDKey.self] }
    set { self[RaiunSceneIDKey.self] = newValue }
  }
}

struct AppLockSettingsSection: View {
  @ObservedObject var access: AppLockController
  let actions: AppLockSettingsActions
  @State private var draft: AppLockPreferences?
  @State private var requestID: UUID?
  @State private var needsActiveScene = false

  var body: some View {
    Section {
      if let saved = access.confirmedSettings {
        let proposed = draft ?? saved
        Toggle(
          "Require device authentication",
          isOn: Binding(
            get: { proposed.enabled },
            set: { enabled in
              draft = AppLockPreferences(
                enabled: enabled,
                backgroundDelay: enabled ? proposed.backgroundDelay : saved.backgroundDelay)
              needsActiveScene = false
            })
        )
        .accessibilityIdentifier("settings.app-lock.enabled")
        .disabled(access.settingsChangeInProgress)
        .raiunSettingsRowSurface()
        if proposed.enabled {
          Picker(
            "Lock after leaving Raiun",
            selection: Binding(
              get: { proposed.backgroundDelay },
              set: { delay in
                draft = AppLockPreferences(enabled: true, backgroundDelay: delay)
                needsActiveScene = false
              })
          ) {
            ForEach(AppLockPolicy.BackgroundDelay.allCases, id: \.self) { delay in
              Text(Self.label(delay)).tag(delay)
            }
          }
          .accessibilityIdentifier("settings.app-lock.delay")
          .disabled(access.settingsChangeInProgress)
          .raiunSettingsRowSurface()
        }
        if access.settingsChangeInProgress {
          ProgressView("Checking device authentication…")
            .raiunSettingsRowSurface()
          if let requestID {
            Button("Cancel change", role: .cancel) { actions.cancel(requestID) }
              .raiunSettingsRowSurface(.secondary)
          }
        } else if proposed != saved {
          Button("Save App Lock settings") {
            requestID = actions.request(proposed)
            needsActiveScene = requestID == nil && access.authenticationError == nil
          }
          .accessibilityIdentifier("settings.app-lock.save")
          .raiunSettingsRowSurface(.primary)
        }
        if let error = access.authenticationError {
          Text(error.localizedDescription).fixedSize(horizontal: false, vertical: true)
            .raiunSettingsRowSurface()
        } else if needsActiveScene {
          Text("App Lock settings could not start. Try again while Raiun is active.")
            .fixedSize(horizontal: false, vertical: true)
            .raiunSettingsRowSurface()
        }
      }
    } header: {
      Text("App Lock")
    } footer: {
      Text("Use Face ID, Touch ID, or your device passcode to open Raiun after it locks.")
    }
    .onChange(of: access.confirmedSettings) { _, _ in
      draft = nil
      requestID = nil
      needsActiveScene = false
    }
  }

  private static func label(_ delay: AppLockPolicy.BackgroundDelay) -> LocalizedStringKey {
    switch delay {
    case .immediate: "Immediately"
    case .oneMinute: "After 1 minute"
    case .fiveMinutes: "After 5 minutes"
    case .thirtyMinutes: "After 30 minutes"
    }
  }
}
