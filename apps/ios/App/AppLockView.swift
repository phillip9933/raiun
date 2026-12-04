import SwiftUI

/// Sanitized presentation only. The owner supplies current state and authorizes every intent.
/// This view does not mount, conceal or grant access to protected content.
struct AppLockView: View {
  let phase: AppLockController.Phase
  let authenticationError: DeviceAuthenticationError?
  enum Action: String, Equatable { case unlock, retry, reconcile }
  let action: Action?
  let waitingForProtectedData: Bool
  let onAction: () -> Void

  var body: some View {
    ScrollView {
      VStack(spacing: 24) {
        Image(systemName: "lock.shield")
          .font(.largeTitle)
          .accessibilityHidden(true)
        Text(heading)
          .font(.title2.weight(.semibold))
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityAddTraits(.isHeader)
          .accessibilityIdentifier("app-lock.heading")
        Text(explanation)
          .font(.body)
          .foregroundStyle(RaiunTheme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("app-lock.status")
        if showsProgress {
          ProgressView()
            .accessibilityLabel(Text(explanation))
            .accessibilityIdentifier("app-lock.progress")
        }
        if phase == .locked || phase == .blocked,
          let authenticationError, authenticationError != .cancelled
        {
          Text(authenticationError.localizedDescription)
            .font(.body)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("app-lock.authentication-error")
        }
        if let action {
          Button(action: onAction) {
            Text(action == .unlock ? "Unlock" : action == .retry ? "Retry" : "Reconcile settings")
              .font(.body)
              .foregroundStyle(Color(.systemBackground))
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, minHeight: 48)
          }
          .buttonStyle(.borderedProminent)
          .tint(Color(.label))
          .accessibilityIdentifier("app-lock.\(action.rawValue)")
        }
      }
      .multilineTextAlignment(.center)
      .frame(maxWidth: .infinity)
      .padding(24)
    }
    .background(Color(.systemBackground).ignoresSafeArea())
  }

  private var heading: String {
    switch phase {
    case .locked, .authenticating: "Raiun is locked"
    case .blocked: "App data is unavailable"
    case .ready: "Raiun"
    case .bootstrapping, .draining, .preparing: "Opening Raiun"
    }
  }

  private var explanation: String {
    if waitingForProtectedData { return "Unlock your device to make protected app data available." }
    if action == .reconcile {
      return "App lock settings need a fresh check with device authentication."
    }
    return switch phase {
    case .bootstrapping: "Checking app lock settings…"
    case .locked: "Use device authentication to unlock app data."
    case .authenticating: "Complete device authentication to continue."
    case .draining: "Finishing previous activity…"
    case .preparing: "Preparing protected app data…"
    case .ready: "App data is ready."
    case .blocked:
      "Raiun could not validate its settings or prepare local data. Retry to check again."
    }
  }

  private var showsProgress: Bool {
    switch phase {
    case .bootstrapping, .authenticating, .draining, .preparing: true
    case .locked, .ready, .blocked: false
    }
  }
}
