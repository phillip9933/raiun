import Combine
import Foundation
import SwiftUI
import Synchronization
import UIKit

private final class LocalOCNoteAttempt: Sendable {
  private enum State: Equatable {
    case waiting, selected, revoked
  }

  private let state = Mutex(State.waiting)

  var isCurrent: Bool { state.withLock { $0 != .revoked } }

  func acceptSelection() -> Bool {
    state.withLock {
      guard $0 == .waiting else { return false }
      $0 = .selected
      return true
    }
  }

  func cancelSelection() -> Bool {
    state.withLock {
      guard $0 == .waiting else { return false }
      $0 = .revoked
      return true
    }
  }

  func revoke() { state.withLock { $0 = .revoked } }

  func requireCurrent() throws {
    try Task.checkCancellation()
    guard isCurrent else { throw CancellationError() }
  }
}

struct LocalOCNoteView: View {
  let access: LocalOCNoteAccess

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @State private var attempt = LocalOCNoteAttempt()
  @State private var closed = false
  @State private var pickerStarted = false
  @State private var pickerPresented = false
  @State private var pickerDismissed = false
  @State private var pendingURL: URL?
  @State private var readRevision: UUID?
  @State private var work: Task<Void, Never>?
  @State private var owner: OCNoteReadOnlyController?
  @State private var ready = false
  @State private var failure: LocalizedStringKey?

  private var accessIsCurrent: Bool {
    store.localOCNoteAccessIsCurrent(access)
  }

  private var readIsCurrent: Bool {
    guard let readRevision else { return true }
    return currentRead(readRevision)
  }

  var body: some View {
    NavigationStack {
      ZStack {
        if !closed && accessIsCurrent && readIsCurrent {
          if let owner {
            OCNoteReadOnlyView(owner: owner)
              .accessibilityHidden(!ready)
          }
          if let failure {
            Text(failure)
              .padding()
              .accessibilityIdentifier("local-note.error")
          } else if !ready {
            ProgressView("Opening local note…")
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .privacySensitive()
      .navigationTitle("Local note")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close", role: .cancel, action: close)
            .accessibilityIdentifier("local-note.close")
        }
      }
    }
    .accessibilityIdentifier("screen.local-note")
    .interactiveDismissDisabled()
    .sheet(isPresented: $pickerPresented, onDismiss: didDismissPicker) {
      RaiunDocumentPicker(
        contentTypes: OCNoteImport.pickerContentTypes, asCopy: false,
        accessibilityIdentifier: "local-note.document-picker", onSelected: didSelect,
        onCancel: cancelPicker)
    }
    .task { advance() }
    .onChange(of: accessIsCurrent, initial: true) { _, current in
      if !current { close() }
    }
    .onChange(of: readIsCurrent) { _, current in
      if !current { close() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background || (phase != .active && readRevision != nil) {
        close()
      } else if phase == .active {
        advance()
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
    ) { _ in
      if readRevision != nil { close() }
    }
    .onReceive(
      NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
    ) { _ in
      advance()
    }
    .onReceive(
      NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
    ) { _ in
      close()
    }
    .onDisappear { retire() }
  }

  private func didSelect(_ urls: [URL]) {
    guard pickerStarted, !pickerDismissed, attempt.acceptSelection() else { return }
    guard accessIsCurrent, scenePhase != .background else {
      close()
      return
    }
    if urls.count == 1, let url = urls.first {
      pendingURL = url
    } else {
      failure = "Choose one .ocnote file."
    }
    pickerPresented = false
  }

  private func cancelPicker() {
    guard !pickerDismissed, attempt.cancelSelection() else { return }
    pickerPresented = false
  }

  private func didDismissPicker() {
    guard !closed else { return }
    pickerDismissed = true
    if pendingURL == nil && failure == nil {
      close()
    } else {
      advance()
    }
  }

  private func advance() {
    guard attempt.isCurrent, accessIsCurrent, scenePhase == .active,
      let revision = store.localOCNoteReadRevision(access)
    else { return }
    if !pickerStarted {
      pickerStarted = true
      pickerPresented = true
      return
    }
    // Some providers inactivate the scene while their UI returns. Hold only the URL until both
    // the original picker is dismissed and the same admitted scene can start a new read.
    guard pickerDismissed, readRevision == nil, let url = pendingURL else { return }
    pendingURL = nil
    readRevision = revision
    read(url, revision: revision)
  }

  private func read(_ url: URL, revision: UUID) {
    let attempt = attempt
    work = Task {
      defer { work = nil }
      do {
        let document = try await store.readLocalOCNote(
          [url], access: access, revision: revision,
          requireCurrentAttempt: { try attempt.requireCurrent() })
        try attempt.requireCurrent()
        guard currentRead(revision) else {
          close()
          return
        }
        owner = OCNoteReadOnlyController(
          document: document, presentation: presentation,
          admitted: { currentRead(revision) },
          onStatus: { status in receiveStatus(status, revision: revision) })
      } catch {
        guard attempt.isCurrent else { return }
        guard currentRead(revision) else {
          close()
          return
        }
        if !Task.isCancelled { failure = importFailure(error) }
      }
    }
  }

  private func currentRead(_ revision: UUID) -> Bool {
    attempt.isCurrent && scenePhase == .active && readRevision == revision
      && store.isLocalOCNoteReadCurrent(access, revision: revision)
  }

  private var presentation: OCNoteReadOnlyController.Presentation {
    let dark = colorScheme == .dark
    return .init(
      label: String(localized: "Read-only note"), imageLabel: String(localized: "Image"),
      foreground: dark ? 0xFF_FFFF : 0, background: dark ? 0 : 0xFF_FFFF, dark: dark)
  }

  private func receiveStatus(_ status: OCNoteReadOnlyController.Status, revision: UUID) {
    guard currentRead(revision) else {
      close()
      return
    }
    switch status {
    case .ready:
      ready = true
    case .unsupported:
      owner = nil
      failure = "This note uses an unsupported format."
    case .unavailable:
      owner = nil
      failure = "This note could not be displayed."
    }
  }

  private func importFailure(_ error: Error) -> LocalizedStringKey {
    switch error as? OCNoteImportError {
    case .invalidSelection?: "Choose one .ocnote file."
    case .tooLarge?: "Local notes can be up to 256 KiB."
    case .invalidUTF8?: "This note uses an unsupported format."
    default: "This local note could not be opened."
    }
  }

  private func close() {
    guard !closed else { return }
    retire()
    dismiss()
  }

  private func retire() {
    closed = true
    attempt.revoke()
    pendingURL = nil
    readRevision = nil
    pickerPresented = false
    work?.cancel()
    work = nil
    owner?.revoke()
    owner = nil
    ready = false
    failure = nil
  }
}
