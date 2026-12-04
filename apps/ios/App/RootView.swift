import Foundation
import RaiunCore
import SwiftUI

struct RootView: View {
  private let admittedShortcutScene: @MainActor () -> UUID?
  @Environment(\.scenePhase) private var scenePhase

  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @ObservedObject private var pickerCopies = UploadPickerCopies.shared
  @State private var folderPrompt: SavedFolderPrompt?
  @State private var folderToOpen: SavedFolderSelection?
  @State private var filesRequest: UUID?

  private struct SavedFolderScene {
    let sceneEpoch: UUID
    let context: AccountSearchContext
    let admission: AppLockController.Admission
  }

  private struct SavedFolderPrompt: Identifiable {
    let id = UUID()
    let scene: SavedFolderScene
    let records: [SavedFolderShortcut]
  }

  private struct SavedFolderSelection: Identifiable {
    let id = UUID()
    let scene: SavedFolderScene
    let folderID: UUID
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
    .sheet(item: $folderPrompt) { prompt in
      SavedFoldersView(
        records: prompt.records,
        open: { folderID in
          guard folderPrompt?.id == prompt.id, savedFolderSceneIsCurrent(prompt.scene) else {
            return
          }
          folderToOpen = SavedFolderSelection(scene: prompt.scene, folderID: folderID)
          folderPrompt = nil
        },
        remove: { folderID in
          guard folderPrompt?.id == prompt.id, savedFolderSceneIsCurrent(prompt.scene) else {
            throw FolderShortcutError.unavailable
          }
          return try store.removeSavedFolder(folderID, context: prompt.scene.context)
        })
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
    guard !store.isUITest, let sceneEpoch = admittedShortcutScene(), folderPrompt == nil,
      folderToOpen == nil, store.message == nil, library.message == nil,
      let context = store.searchContext(), let admission = try? store.appLock.captureAdmission(),
      request?.claim() ?? true
    else { return }
    do {
      folderPrompt = SavedFolderPrompt(
        scene: SavedFolderScene(sceneEpoch: sceneEpoch, context: context, admission: admission),
        records: try store.savedFolders(context: context))
    } catch {
      store.message = String(localized: "Could not read saved folders.")
    }
  }

  private func clearFolderShortcut() {
    folderPrompt = nil
    folderToOpen = nil
  }

  private func savedFolderSceneIsCurrent(_ scene: SavedFolderScene) -> Bool {
    scenePhase == .active && admittedShortcutScene() == scene.sceneEpoch
      && store.appLock.accepts(scene.admission) && store.searchContextIsCurrent(scene.context)
  }

  private func openSavedFolder(_ selection: SavedFolderSelection) async {
    defer {
      if folderToOpen?.id == selection.id { clearFolderShortcut() }
    }
    let scene = selection.scene
    do {
      guard savedFolderSceneIsCurrent(scene), folderToOpen?.id == selection.id else { return }
      try await store.withSavedFolderShortcut(selection.folderID, context: scene.context) {
        location, children in
        guard savedFolderSceneIsCurrent(scene), folderToOpen?.id == selection.id else { return }
        try store.installSearchLocation(
          location, context: scene.context, verifiedFolderChildren: children)
        filesRequest = UUID()
      }
    } catch {
      if !Task.isCancelled, savedFolderSceneIsCurrent(scene), folderToOpen?.id == selection.id
      {
        store.message = String(localized: "The saved folder is unavailable.")
      }
    }
  }
}
