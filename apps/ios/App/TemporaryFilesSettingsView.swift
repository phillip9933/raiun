import SwiftUI

struct TemporaryFilesSettingsView: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @EnvironmentObject private var store: AppStore
  @ObservedObject var previews: OnlinePreviewModel
  @ObservedObject private var pickerCopies = UploadPickerCopies.shared
  @State private var retryFailed = false

  var body: some View {
    Form {
      Section {
        if account == nil {
          Text("Select an account")
        } else if let account, needsCleanup(for: account) {
          Button("Retry cleanup") { retryCleanup(for: account) }
            .disabled(previews.busy)
            .accessibilityIdentifier("settings.temporary-files.retry")
          if retryFailed {
            Text("Cleanup is still pending. Unlock your device and try again.")
              .foregroundStyle(theme.mutedText)
          }
        } else {
          Text("No cleanup is pending.")
            .accessibilityIdentifier("settings.temporary-files.ready")
        }
      } footer: {
        Text("Raiun removes temporary preview and import copies after use.")
          .foregroundStyle(theme.mutedText)
      }
    }
    .scrollContentBackground(.hidden)
    .background(theme.canvas)
    .navigationTitle("Temporary local files")
    .opaqueNavigationBarOnModernIOS()
    .onChange(of: store.selectedAccount) { _, _ in retryFailed = false }
    .onChange(of: scenePhase) { _, _ in retryFailed = false }
  }

  private var account: SavedAccount? {
    guard scenePhase == .active, store.contentIsReady, !store.recoveryRequired,
      !store.recoveryInProgress, let sceneID, store.appLock.ownerSceneRevision(sceneID) != nil
    else { return nil }
    return store.selectedAccount
  }

  private func needsCleanup(for account: SavedAccount) -> Bool {
    previews.hasFailedCleanup(accountID: account.id)
      || pickerCopies.hasFailedCleanup(accountID: account.id)
  }

  private func retryCleanup(for target: SavedAccount) {
    guard target == account, !store.isUITest, !previews.busy else { return }
    if previews.hasFailedCleanup(accountID: target.id) { previews.retryCleanup() }
    if pickerCopies.hasFailedCleanup(accountID: target.id) {
      do { try pickerCopies.retryFailed(accountID: target.id) } catch {
        retryFailed = true
        return
      }
    }
    retryFailed = needsCleanup(for: target)
  }
}
