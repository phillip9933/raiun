#if RAIUN_VAULT_LINKED
  import Combine
  import SwiftUI
  import UIKit

  @MainActor
  enum VaultBiometricReset {
    enum Outcome: Equatable {
      case stale, savedUnlocksRemoved, failed
    }

    static func perform(
      accountID: String, isCurrent: () -> Bool, revokePending: () -> Void,
      keychain: VaultBiometricKeychain
    ) -> Outcome {
      guard isCurrent() else { return .stale }
      revokePending()
      guard isCurrent() else { return .stale }
      do {
        let key = VaultBiometricKeychain.accountKey(forLocalAccountID: accountID)
        try keychain.forgetAccount(accountKey: key)
        return .savedUnlocksRemoved
      } catch {
        return .failed
      }
    }
  }

  struct VaultBiometricResetSettings: View {
    private struct Confirmation {
      let context: AccountSearchContext
      let scene: AppLockSceneState.ID
      let sceneRevision: UUID
      let admission: AppLockController.Admission
    }

    @EnvironmentObject private var store: AppStore
    @Environment(\.raiunSceneID) private var sceneID
    @Environment(\.scenePhase) private var scenePhase
    @State private var confirmation: Confirmation?
    @State private var showingConfirmation = false
    @State private var outcome: VaultBiometricReset.Outcome?

    var body: some View {
      Form {
        Section {
          Button("Forget vault biometric unlocks", role: .destructive) {
            guard let scope = captureConfirmation() else { return }
            outcome = nil
            confirmation = scope
            showingConfirmation = true
          }
          .disabled(captureConfirmation() == nil)
          .accessibilityIdentifier("settings.encrypted-preferences.forget")
          .raiunSettingsRowSurface()

          if outcome == .savedUnlocksRemoved {
            Text("Saved vault biometric unlocks were removed.")
              .raiunSettingsRowSurface()
          } else if outcome == .failed {
            Text("Saved vault biometric unlocks could not be removed. Try again.")
              .raiunSettingsRowSurface()
          }
        } footer: {
          Text("This affects only the selected account on this device.")
        }
      }
      .scrollContentBackground(.hidden)
      .background { RaiunSettingsBackground() }
      .navigationTitle("Encrypted preferences")
      .opaqueNavigationBarOnModernIOS()
      .alert(
        "Forget vault biometric unlocks?",
        isPresented: $showingConfirmation, presenting: confirmation
      ) { scope in
        Button("Cancel", role: .cancel) { clearPresentation() }
        Button("Forget vault biometric unlocks", role: .destructive) { confirm(scope) }
      } message: { scope in
        Text(
          "Vaults for \(scope.context.account.displayName) will require passwords again on this device."
        )
      }
      .onChange(of: sceneID) { _, _ in clearPresentation() }
      .onChange(of: scenePhase) { _, _ in clearPresentation() }
      .onChange(of: store.contextGeneration) { _, _ in clearPresentation() }
      .onChange(of: store.contentIsReady) { _, _ in clearPresentation() }
      .onChange(of: store.recoveryRequired) { _, _ in clearPresentation() }
      .onChange(of: store.recoveryInProgress) { _, _ in clearPresentation() }
      .onDisappear { clearPresentation() }
      .onReceive(
        NotificationCenter.default.publisher(
          for: UIApplication.protectedDataWillBecomeUnavailableNotification)
      ) { _ in
        clearPresentation()
      }
    }

    private func captureConfirmation() -> Confirmation? {
      guard let scene = sceneID, let revision = store.appLock.ownerSceneRevision(scene),
        let context = store.searchContext(),
        let admission = try? store.appLock.captureAdmission()
      else { return nil }
      let scope = Confirmation(
        context: context, scene: scene, sceneRevision: revision, admission: admission)
      return isCurrent(scope) ? scope : nil
    }

    private func isCurrent(_ scope: Confirmation) -> Bool {
      !store.isUITest && !store.loading && scenePhase == .active && sceneID == scope.scene
        && UIApplication.shared.applicationState == .active
        && UIApplication.shared.isProtectedDataAvailable
        && store.appLock.accepts(scope.admission)
        && store.appLock.ownerSceneRevision(scope.scene) == scope.sceneRevision
        && store.searchContextIsCurrent(scope.context)
        && store.selectedAccount?.id.utf8.elementsEqual(scope.context.account.id.utf8) == true
        && store.library.isAccountAdmitted(scope.context.account.id)
        && !store.library.pendingLocalRecoveryAccounts.contains(scope.context.account.id)
    }

    private func confirm(_ scope: Confirmation) {
      guard confirmation?.context.id == scope.context.id else { return }
      clearPresentation()
      outcome = VaultBiometricReset.perform(
        accountID: scope.context.account.id, isCurrent: { isCurrent(scope) },
        revokePending: { store.encryptedSpaceBrowser.revoke() },
        keychain: VaultBiometricKeychain()
      )
    }

    private func clearPresentation() {
      showingConfirmation = false
      confirmation = nil
      outcome = nil
    }
  }
#endif
