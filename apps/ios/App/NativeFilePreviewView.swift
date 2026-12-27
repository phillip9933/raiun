import Foundation
import RaiunCore
import SwiftUI
import UIKit

struct NativeFilePreviewView: View {
  let target: FileActionsTarget
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var phase
  @State private var requested: NativePreviewAccess?
  @State private var preview: NativeFilePreview?
  @State private var failed = false
  @State private var archiveSave: ArchiveMemberSaveCandidate?
  @State private var archivePickerActive = false

  private var contextIsCurrent: Bool {
    guard let sceneID else { return false }
    if let requested {
      return requested.scene == sceneID && requested.isCurrent(in: store)
    }
    return store.serverDocumentAppsTargetIsCurrent(target)
  }

  private var mayShowContents: Bool {
    guard phase == .active, let sceneID else { return false }
    return contextIsCurrent && store.appLock.ownerSceneRevision(sceneID) != nil
  }

  var body: some View {
    NavigationStack {
      Group {
        if mayShowContents {
          if requested == nil {
            List {
              Text(verbatim: target.item.name).font(.headline)
              if let size = target.item.size {
                Text(verbatim: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
              }
              Text(
                "Raiun reads the file from your server for this preview. The original stays unchanged."
              )
              Button("Load preview", action: requestPreview)
                .buttonStyle(.borderedProminent)
            }
          } else {
            if let preview {
              NativePreviewContents(preview: preview, name: target.item.name) { candidate in
                if mayShowContents { archiveSave = candidate }
              }
            } else if failed {
              unavailable
            } else {
              ProgressView().accessibilityLabel("Load preview")
            }
          }
        } else {
          unavailable
        }
      }
      .navigationTitle("Preview in Raiun")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { close() }
        }
      }
    }
    .privacySensitive()
    .sheet(item: $archiveSave) { candidate in
      if let requested {
        NativeArchiveSaveView(
          candidate: candidate, access: requested, pickerActive: $archivePickerActive)
      }
    }
    .task(id: requested?.id) { if let requested { await load(requested) } }
    .onChange(of: contextIsCurrent) { _, current in
      if !current { close() }
    }
    .onChange(of: phase) { _, phase in
      if phase == .background || (phase != .active && !archivePickerActive) { close() }
    }
    .onReceive(store.appLock.objectWillChange) { _ in
      guard let requested else { return }
      if !contextIsCurrent
        || (!archivePickerActive && store.appLock.ownerSceneRevision(requested.scene) == nil)
      {
        close()
      }
    }
    .onDisappear { clear() }
  }

  private var unavailable: some View {
    Text("Couldn’t verify or preview this file. Refresh the folder and check the file format.")
      .padding()
  }

  private func close() {
    clear()
    dismiss()
  }

  private func clear() {
    archiveSave = nil
    archivePickerActive = false
    requested = nil
    preview = nil
    failed = false
  }

  private func requestPreview() {
    guard mayShowContents, let sceneID, requested == nil else { return }
    do {
      requested = try NativePreviewAccess(target: target, scene: sceneID, in: store)
    } catch {
      close()
    }
  }

  private func load(_ request: NativePreviewAccess) async {
    do {
      let result = try await store.readNativePreview(request)
      guard !Task.isCancelled, mayShowContents, requested?.id == request.id else { return }
      preview = result
    } catch {
      guard !Task.isCancelled, mayShowContents, requested?.id == request.id else { return }
      failed = true
    }
  }
}

/// Binds every read from the preview to the exact admitted archive or document and its parent.
struct NativePreviewAccess: Sendable {
  let id = UUID()
  let target: FileActionsTarget
  let destination: OrdinaryFolderDestination
  let scene: AppLockSceneState.ID
  let initialSceneRevision: UUID
  let admission: AppLockController.Admission
  private let connection: UUID
  private let signIn: UUID

  @MainActor
  init(target: FileActionsTarget, scene: AppLockSceneState.ID, in store: AppStore) throws {
    guard let destination = store.folderDestination(),
      store.folderDestinationIsCurrent(destination),
      store.serverDocumentAppsTargetIsCurrent(target),
      NativeFilePreview.supports(target.item, in: target.space),
      let revision = store.appLock.ownerSceneRevision(scene)
    else { throw CancellationError() }
    self.target = target
    self.destination = destination
    self.scene = scene
    initialSceneRevision = revision
    admission = try store.appLock.captureAdmission()
    connection = store.browsingConnectionRevision
    signIn = store.browserSignInRevision
  }

  @MainActor
  func isCurrent(in store: AppStore) -> Bool {
    store.appLock.accepts(admission) && UIApplication.shared.isProtectedDataAvailable
      && store.serverDocumentAppsTargetIsCurrent(target)
      && store.folderDestinationIsCurrent(destination)
      && store.browsingConnectionRevision == connection && store.browserSignInRevision == signIn
  }

  @MainActor
  func activeRevision(in store: AppStore) -> UUID? {
    guard isCurrent(in: store), UIApplication.shared.applicationState == .active else { return nil }
    return store.appLock.ownerSceneRevision(scene)
  }
}

extension AppStore {
  func readNativePreview(_ access: NativePreviewAccess) async throws -> NativeFilePreview {
    let (item, space) = (access.target.item, access.target.space)
    return try await withNativePreviewReader(access, revision: access.initialSceneRevision) {
      reader, authorization, requireCurrent in
      try await reader.preview(
        for: item, in: space, credential: authorization,
        expectedParentID: access.destination.folderItemID, requireCurrent: requireCurrent)
    }
  }

  func withNativePreviewReader<Value: Sendable>(
    _ access: NativePreviewAccess, revision: UUID,
    operation: @escaping @Sendable (
      OrdinaryFileCopyReader, AccessCredential, @escaping @Sendable () async throws -> Void
    ) async throws -> Value
  ) async throws -> Value {
    let check: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard access.activeRevision(in: self) == revision else { throw CancellationError() }
    }
    try check()
    let saved = access.target.session.account
    let (item, space) = (access.target.item, access.target.space)
    let reader = browsingTransport(saved, admission: access.admission, requireCurrent: check)
      .ordinaryCopyReader(account: makeClient(saved).account, item: item, space: space)
    let authorization = try await credential(saved)
    try check()
    let result = try await network {
      try await operation(reader, authorization) { try await check() }
    }
    try check()
    return result
  }
}
