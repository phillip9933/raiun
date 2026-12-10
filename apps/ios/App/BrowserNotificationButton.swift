import RaiunCore
import SwiftUI

/// The Files header keeps only the foreground account's count in memory.
struct BrowserNotificationButton: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @State private var result: Count?

  let enabled: Bool
  let inboxOpen: Bool
  let openInbox: @MainActor () -> Void

  private struct Scope: Equatable {
    let generation: UUID
    let scene: AppLockSceneState.ID
    let revision: UUID
  }

  private struct Count {
    let scope: Scope
    let value: Int
  }

  private var scope: Scope? {
    guard !inboxOpen, !store.isUITest, scenePhase == .active, store.contentIsReady,
      !store.recoveryRequired, !store.recoveryInProgress, store.selectedAccount != nil, let sceneID,
      let revision = store.appLock.ownerSceneRevision(sceneID)
    else { return nil }
    return Scope(generation: store.contextGeneration, scene: sceneID, revision: revision)
  }

  private var count: Int? {
    guard let scope, let result, result.scope == scope, result.value > 0 else { return nil }
    return result.value
  }

  var body: some View {
    let current = scope
    Button(action: openInbox) {
      Image(systemName: "bell")
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
    .accessibilityLabel("Notifications")
    .overlay(alignment: .topTrailing) {
      if let count {
        Text(min(count, 99), format: .number)
          .font(.system(size: 11, weight: .semibold, design: .monospaced))
          .foregroundStyle(Color(uiColor: .systemBackground))
          .padding(.horizontal, 4)
          .frame(minWidth: 17, minHeight: 17)
          .background(Color(uiColor: .label), in: Capsule())
          .accessibilityHidden(true)
          .allowsHitTesting(false)
      }
    }
    .disabled(!enabled)
    .accessibilityIdentifier("files.notifications")
    .accessibilityValue(count.map { Text($0, format: .number) } ?? Text(""))
    .task(id: current) {
      guard !Task.isCancelled else { return }
      if result?.scope != current { result = nil }
      guard let current else { return }
      await poll(current)
    }
  }

  private func poll(_ requested: Scope) async {
    guard scope == requested, let admission = try? store.appLock.captureAdmission() else { return }
    let isCurrent: @MainActor () -> Bool = {
      !Task.isCancelled && scope == requested
        && (try? store.appLock.require(admission)) != nil
    }
    while isCurrent() {
      if let context = store.notificationsContext(),
        let services = try? store.notificationsServices(context: context, sceneIsActive: isCurrent)
      {
        do {
          let rows = try await services.list()
          guard isCurrent() else { return }
          if services.current() { result = Count(scope: requested, value: rows.count) }
        } catch {
          guard isCurrent() else { return }
          if services.current() {
            result = nil
            if let cloud = error as? CloudError,
              [.http(401), .http(403), .http(404)].contains(cloud)
            {
              return
            }
          }
        }
      }
      do {
        try await Task.sleep(for: .seconds(30))
      } catch {
        return
      }
    }
  }
}
