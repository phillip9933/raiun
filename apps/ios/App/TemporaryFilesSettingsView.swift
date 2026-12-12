import RaiunCore
import SwiftUI

struct TemporaryFilesSettingsView: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @EnvironmentObject private var store: AppStore
  @ObservedObject var previews: OnlinePreviewModel
  @ObservedObject private var pickerCopies = UploadPickerCopies.shared
  @State private var retryFailed = false
  @State private var confirmation: AccountSearchContext?
  @State private var outcome: LocalizedStringKey?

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
      Section {
        if let context = confirmation {
          Text("Clear temporary copies?").font(.headline)
          Text("Remove unused previews and failed import copies for this account on this device.")
            .fixedSize(horizontal: false, vertical: true)
          Button("Cancel", role: .cancel) { confirmation = nil }
            .accessibilityIdentifier("settings.temporary-files.cancel")
          Button("Clear temporary copies", role: .destructive) {
            confirmation = nil
            clear(context)
          }
          .disabled(store.isUITest || !canClear || !store.searchContextIsCurrent(context))
          .accessibilityIdentifier("settings.temporary-files.confirm")
        } else {
          Button("Clear temporary copies now", systemImage: "trash", role: .destructive) {
            guard canClear else { return }
            outcome = nil
            confirmation = store.searchContext()
          }
          .disabled(!canClear)
          .accessibilityIdentifier("settings.temporary-files.clear")
        }
        if let outcome {
          Text(outcome).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("settings.temporary-files.result")
        }
      } footer: {
        Text("Offline files, active transfers and cloud originals are kept.")
      }
      .raiunSettingsRowSurface()
    }
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .navigationTitle("Temporary local files")
    .opaqueNavigationBarOnModernIOS()
    .onChange(of: store.selectedAccount) { _, _ in reset() }
    .onChange(of: store.contextGeneration) { _, _ in reset() }
    .onChange(of: scenePhase) { _, _ in reset() }
  }

  private var canClear: Bool {
    account != nil && store.searchContext() != nil && !previews.busy
      && !store.folderBackupRuns.running
  }

  private func reset() {
    confirmation = nil
    outcome = nil
    retryFailed = false
  }

  private func clear(_ context: AccountSearchContext) {
    guard !store.isUITest, store.searchContextIsCurrent(context), account == context.account,
      !previews.busy, !store.loading, !store.folderBackupRuns.running
    else { return }
    let id = context.account.id
    do {
      let result = try previews.clearUnusedPreviews(
        accountID: id, files: PreviewFiles(root: FileLibraryDisk.root()))
      // Only failed receipts are eligible. Other picker copies can still be in use.
      try pickerCopies.retryFailed(accountID: id)
      retryFailed = false
      outcome =
        result.more
        ? "More temporary copies remain. Clear again to continue."
        : "Temporary cleanup complete."
    } catch {
      outcome = "Cleanup is still pending. Unlock your device and try again."
    }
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
    outcome = nil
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
