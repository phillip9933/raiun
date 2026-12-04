import Foundation
import SwiftUI

struct RootView: View {
  private let admittedShortcutScene: @MainActor () -> UUID?
  @Environment(\.scenePhase) private var scenePhase

  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @ObservedObject private var pickerCopies = UploadPickerCopies.shared
  @State private var folderPrompt: SavedFolderPrompt?
  @State private var showingFolderPrompt = false
  @State private var folderToOpen: SavedFolderPrompt?
  @State private var filesRequest: UUID?

  private struct SavedFolderPrompt: Identifiable {
    let id = UUID()
    let sceneEpoch: UUID
    let folderID: UUID
    let context: AccountSearchContext
    let admission: AppLockController.Admission
  }

  init(admittedShortcutScene: @escaping @MainActor () -> UUID? = { nil }) {
    self.admittedShortcutScene = admittedShortcutScene
  }

  var body: some View {
    Group {
      if store.recoveryRequired {
        ContentUnavailableView {
          Label(
            "Account recovery required", systemImage: "person.crop.circle.badge.exclamationmark")
        } description: {
          Text("Unlock your device and retry to finish opening or removing saved accounts.")
        } actions: {
          Button("Retry") { Task { await store.retryRecovery() } }
            .disabled(store.recoveryInProgress)
          if store.recoveryInProgress { ProgressView() }
        }
      } else if store.accounts.isEmpty {
        LoginView()
      } else {
        AppNavigation(filesRequest: filesRequest) {
          BrowserView(showSavedFolder: { showSavedFolders() })
        } offline: {
          OfflineView()
        } transfers: {
          TransfersView()
        } settings: {
          SettingsView()
        }
      }
    }
    .onReceive(SavedFolderShortcutRequest.requests) { request in
      showSavedFolders(request)
    }
    .task(id: folderToOpen?.id) {
      if let prompt = folderToOpen { await openSavedFolder(prompt) }
    }
    .onChange(of: store.contextGeneration) { _, _ in clearFolderShortcut() }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { clearFolderShortcut() }
    }
    .alert("Saved Folders", isPresented: $showingFolderPrompt, presenting: folderPrompt) { prompt in
      Button("Open saved folder") {
        guard admittedShortcutScene() == prompt.sceneEpoch,
          store.appLock.accepts(prompt.admission),
          store.searchContextIsCurrent(prompt.context)
        else { return }
        folderToOpen = prompt
      }
      Button("Cancel", role: .cancel) { folderPrompt = nil }
    } message: { _ in
      Text("Open the saved folder for the current account?")
    }
    .background(
      LocalPreviewAnchor(presenter: store.localPreview)
        .frame(width: 0, height: 0).allowsHitTesting(false)
    )
    .safeAreaInset(edge: .bottom) {
      OnlinePreviewRecoveryView(model: store.onlinePreview) { store.retryPreviewCleanup() }
      if pickerCopies.failedCount > 0 {
        Button("Retry temporary file cleanup") {
          do { try pickerCopies.retryFailed() } catch {
            library.message = UploadPickerError.cleanup.localizedDescription
          }
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("app.retry-picker-cleanup")
        .padding()
      }
    }
    .alert(
      "Raiun",
      isPresented: Binding(
        get: { store.message != nil || library.message != nil },
        set: {
          if !$0 {
            store.message = nil
            library.message = nil
          }
        })
    ) {
      Button("OK") {
        store.message = nil
        library.message = nil
      }
    } message: {
      Text(store.message ?? library.message ?? "")
    }
  }

  private func showSavedFolders(_ request: SavedFolderShortcutRequest? = nil) {
    guard !store.isUITest, let sceneEpoch = admittedShortcutScene(), !showingFolderPrompt,
      folderToOpen == nil, store.message == nil, library.message == nil,
      let context = store.searchContext(), let admission = try? store.appLock.captureAdmission(),
      request?.claim() ?? true
    else { return }
    do {
      guard let folderID = try store.savedFolderID(context: context) else {
        store.message = String(localized: "Set a saved folder from its actions in Files.")
        return
      }
      folderPrompt = SavedFolderPrompt(
        sceneEpoch: sceneEpoch, folderID: folderID, context: context, admission: admission)
      showingFolderPrompt = true
    } catch {
      store.message = String(localized: "Could not read the saved folder.")
    }
  }

  private func clearFolderShortcut() {
    showingFolderPrompt = false
    folderPrompt = nil
    folderToOpen = nil
  }

  private func openSavedFolder(_ prompt: SavedFolderPrompt) async {
    defer {
      if folderToOpen?.id == prompt.id { clearFolderShortcut() }
    }
    do {
      try store.appLock.require(prompt.admission)
      guard admittedShortcutScene() == prompt.sceneEpoch, folderToOpen?.id == prompt.id
      else { return }
      try await store.withSavedFolderShortcut(prompt.folderID, context: prompt.context) {
        location, children in
        guard admittedShortcutScene() == prompt.sceneEpoch, folderToOpen?.id == prompt.id
        else { return }
        try store.appLock.require(prompt.admission)
        try store.installSearchLocation(
          location, context: prompt.context, verifiedFolderChildren: children)
        filesRequest = UUID()
      }
    } catch {
      if !Task.isCancelled, admittedShortcutScene() == prompt.sceneEpoch,
        store.appLock.accepts(prompt.admission),
        store.searchContextIsCurrent(prompt.context), folderToOpen?.id == prompt.id
      {
        store.message = String(localized: "The saved folder is unavailable.")
      }
    }
  }
}
