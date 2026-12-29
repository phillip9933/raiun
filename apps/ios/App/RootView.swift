import Foundation
import RaiunCore
import SwiftUI
import UIKit

struct RootView: View {
  private let incomingNote: IncomingNote
  private let presentationObservation: AppLockPresentationObservation
  private let admittedShortcutScene: @MainActor () -> SavedShortcutPresentation?
  @Environment(\.scenePhase) private var scenePhase

  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @ObservedObject private var pickerCopies = UploadPickerCopies.shared
  @State private var shortcutPrompt: SavedShortcutPrompt?
  @State private var afterShelfDismissal: SavedShortcutSelection?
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
    incomingNote: IncomingNote = IncomingNote(),
    admittedShortcutScene: @escaping @MainActor () -> SavedShortcutPresentation? = { nil }
  ) {
    self.incomingNote = incomingNote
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
          admittedScene: { admittedShortcutScene()?.idleEpoch }, openSavedItem: requestSavedItem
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
    .modifier(
      IncomingNoteHost(
        inbox: incomingNote, observation: presentationObservation,
        admitted: { admittedShortcutScene()?.idleEpoch })
    )
    .sheet(item: $shortcutPrompt, onDismiss: openShelfSelection) { prompt in
      SavedItemsView(
        records: prompt.records,
        open: { shortcutID in
          guard isCurrentShelf(prompt) else {
            return
          }
          afterShelfDismissal = SavedShortcutSelection(scene: prompt.scene, shortcutID: shortcutID)
          shortcutPrompt = nil
        },
        remove: { shortcutID in
          guard isCurrentShelf(prompt) else {
            throw FolderShortcutError.unavailable
          }
          return try store.removeSavedItem(shortcutID, context: prompt.scene.context)
        },
        shortcutCode: { shortcutID in
          guard isCurrentShelf(prompt),
            try store.savedItems(context: prompt.scene.context)
              .contains(where: { $0.id == shortcutID })
          else { throw FolderShortcutError.unavailable }
          return shortcutID.uuidString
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
    guard let scene = idleSavedShortcutScene() else { return }
    do {
      shortcutPrompt = SavedShortcutPrompt(
        scene: scene, records: try store.savedItems(context: scene.context))
    } catch {
      store.message = String(localized: "Could not read saved items.")
    }
  }

  private func requestSavedItem(_ id: UUID) {
    guard let scene = idleSavedShortcutScene() else { return }
    shortcutToOpen = SavedShortcutSelection(scene: scene, shortcutID: id)
  }

  private func idleSavedShortcutScene() -> SavedShortcutScene? {
    guard scenePhase == .active, !store.isUITest,
      let sceneEpoch = admittedShortcutScene()?.idleEpoch, afterShelfDismissal == nil,
      shortcutPrompt == nil, shortcutToOpen == nil, store.message == nil, library.message == nil,
      let context = store.searchContext(), let admission = try? store.appLock.captureAdmission()
    else { return nil }
    return SavedShortcutScene(sceneEpoch: sceneEpoch, context: context, admission: admission)
  }

  private func clearSavedShortcut() {
    shortcutPrompt = nil
    afterShelfDismissal = nil
    shortcutToOpen = nil
  }

  private func isCurrentShelf(_ prompt: SavedShortcutPrompt) -> Bool {
    shortcutPrompt?.id == prompt.id && scenePhase == .active
      && admittedShortcutScene()?.owns(prompt.scene.sceneEpoch) == true
      && store.appLock.accepts(prompt.scene.admission)
      && store.searchContextIsCurrent(prompt.scene.context)
  }

  private func openShelfSelection() {
    guard let selection = afterShelfDismissal else { return }
    afterShelfDismissal = nil
    guard shortcutPrompt == nil, shortcutToOpen == nil,
      store.message == nil, library.message == nil,
      savedShortcutSceneIsCurrent(selection.scene)
    else { return }
    shortcutToOpen = selection
  }

  private func savedShortcutSceneIsCurrent(_ scene: SavedShortcutScene) -> Bool {
    scenePhase == .active && admittedShortcutScene()?.idleEpoch == scene.sceneEpoch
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
            scenePhase == .active && admittedShortcutScene()?.owns(scene.sceneEpoch) == true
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
