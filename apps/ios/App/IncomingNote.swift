import Combine
import Foundation
import SwiftUI

/// Each window waits for its own unlocked content host. Never persist an incoming URL or
/// acquire a file-provider grant while waiting for authentication.
@MainActor
final class IncomingNote: ObservableObject {
  @Published private(set) var pendingID: UUID?
  private var pending: (url: URL, deadline: ContinuousClock.Instant)?
  private var expiry: Task<Void, Never>?

  func receive(_ url: URL, now: ContinuousClock.Instant = .now) {
    cancel()
    guard url.absoluteString.utf8.count <= 16_384, (try? OCNoteImport.validateURL(url)) != nil
    else { return }
    let id = UUID()
    pending = (url, now.advanced(by: .seconds(30)))
    pendingID = id
    expiry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(30)) } catch { return }
      if self?.pendingID == id { self?.cancel() }
    }
  }

  func take(_ id: UUID, now: ContinuousClock.Instant = .now) -> URL? {
    guard pendingID == id, let pending else { return nil }
    cancel()
    return now < pending.deadline ? pending.url : nil
  }

  func cancel() {
    expiry?.cancel()
    expiry = nil
    pending = nil
    pendingID = nil
  }
}

@MainActor
struct IncomingNoteHost: ViewModifier {
  @ObservedObject var inbox: IncomingNote
  @ObservedObject var observation: AppLockPresentationObservation
  let admitted: @MainActor () -> UUID?
  @EnvironmentObject private var store: AppStore
  @Environment(\.raiunSceneID) private var scene
  @Environment(\.scenePhase) private var phase
  @State private var selected: Selection?

  private struct Selection: Identifiable {
    let id: UUID
    let access: LocalOCNoteAccess
    let url: URL
  }

  func body(content: Content) -> some View {
    content
      .onChange(of: inbox.pendingID, initial: true) { _, _ in present() }
      .onChange(of: observation.revision) { _, _ in present() }
      .onChange(of: store.contentIsReady) { _, ready in if ready { present() } }
      .onChange(of: phase) { _, _ in present() }
      .onChange(of: store.contextGeneration) { _, _ in
        if selected != nil { selected = nil }
      }
      .sheet(item: $selected, onDismiss: present) { request in
        LocalOCNoteView(access: request.access, incoming: request.url)
      }
  }

  private func present() {
    guard let id = inbox.pendingID, selected == nil, phase == .active,
      admitted() != nil, let access = try? store.captureLocalOCNoteAccess(ownerScene: scene),
      let url = inbox.take(id)
    else { return }
    selected = Selection(id: id, access: access, url: url)
  }
}
