import Foundation
import RaiunCore
import SwiftUI
import UIKit

struct RootView: View {
  private let presentationObservation: AppLockPresentationObservation
  private let admittedShortcutScene: @MainActor () -> UUID?
  @Environment(\.scenePhase) private var scenePhase

  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @ObservedObject private var pickerCopies = UploadPickerCopies.shared
  @State private var shortcutPrompt: SavedShortcutPrompt?
  @State private var shortcutToOpen: SavedShortcutSelection?
  @State private var filesRequest: UUID?

  private struct SavedShortcutScene {
    let sceneEpoch: UUID
    let context: AccountSearchContext
    let admission: AppLockController.Admission
  }

  private struct SavedShortcutPrompt: Identifiable {
    let id = UUID()
    let scene: SavedShortcutScene
    let records: [SavedShortcut]
  }

  private struct SavedShortcutSelection: Identifiable {
    let id = UUID()
    let scene: SavedShortcutScene
    let shortcutID: UUID
  }

  init(
    presentationObservation: AppLockPresentationObservation = AppLockPresentationObservation(),
    admittedShortcutScene: @escaping @MainActor () -> UUID? = { nil }
  ) {
    self.presentationObservation = presentationObservation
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
        AppNavigation(
          filesRequest: filesRequest, presentationObservation: presentationObservation,
          admittedScene: admittedShortcutScene
        ) {
          showSavedItems()
        }
      }
    }
    .onChange(of: store.selectedAccount?.id) { previous, current in
      if previous != nil && previous != current { SavedShortcutRequest.cancel() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background && UIApplication.shared.applicationState == .background {
        SavedShortcutRequest.cancel()
      }
    }
    .task(id: shortcutToOpen?.id) {
      if let prompt = shortcutToOpen { await openSavedItem(prompt) }
    }
    .onChange(of: store.contextGeneration) { _, _ in clearSavedShortcut() }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { clearSavedShortcut() }
    }
    .sheet(item: $shortcutPrompt) { prompt in
      SavedItemsView(
        records: prompt.records,
        open: { shortcutID in
          guard shortcutPrompt?.id == prompt.id, savedShortcutSceneIsCurrent(prompt.scene) else {
            return
          }
          shortcutToOpen = SavedShortcutSelection(scene: prompt.scene, shortcutID: shortcutID)
          shortcutPrompt = nil
        },
        remove: { shortcutID in
          guard shortcutPrompt?.id == prompt.id, savedShortcutSceneIsCurrent(prompt.scene) else {
            throw FolderShortcutError.unavailable
          }
          return try store.removeSavedItem(shortcutID, context: prompt.scene.context)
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

  private func showSavedItems() {
    guard !store.isUITest, let sceneEpoch = admittedShortcutScene(), shortcutPrompt == nil,
      shortcutToOpen == nil, store.message == nil, library.message == nil,
      let context = store.searchContext(), let admission = try? store.appLock.captureAdmission()
    else { return }
    do {
      shortcutPrompt = SavedShortcutPrompt(
        scene: SavedShortcutScene(sceneEpoch: sceneEpoch, context: context, admission: admission),
        records: try store.savedItems(context: context))
    } catch {
      store.message = String(localized: "Could not read saved items.")
    }
  }

  private func clearSavedShortcut() {
    shortcutPrompt = nil
    shortcutToOpen = nil
  }

  private func savedShortcutSceneIsCurrent(_ scene: SavedShortcutScene) -> Bool {
    scenePhase == .active && admittedShortcutScene() == scene.sceneEpoch
      && store.appLock.accepts(scene.admission) && store.searchContextIsCurrent(scene.context)
  }

  private func openSavedItem(_ selection: SavedShortcutSelection) async {
    defer {
      if shortcutToOpen?.id == selection.id { clearSavedShortcut() }
    }
    let scene = selection.scene
    do {
      guard savedShortcutSceneIsCurrent(scene), shortcutToOpen?.id == selection.id else { return }
      try await store.withSavedShortcut(selection.shortcutID, context: scene.context) {
        location, children in
        guard savedShortcutSceneIsCurrent(scene), shortcutToOpen?.id == selection.id else { return }
        try store.installSearchLocation(
          location, context: scene.context, verifiedFolderChildren: children)
        filesRequest = UUID()
        if !location.item.isFolder {
          store.preview(location.item) {
            scenePhase == .active && admittedShortcutScene() == scene.sceneEpoch
              && store.appLock.accepts(scene.admission)
          }
        }
      }
    } catch {
      if !Task.isCancelled, savedShortcutSceneIsCurrent(scene), shortcutToOpen?.id == selection.id {
        store.message = String(localized: "The saved item is unavailable.")
      }
    }
  }
}
