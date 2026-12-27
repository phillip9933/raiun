import RaiunCore
import SwiftUI

struct ServerWebFileAction: View {
  let target: FileActionsTarget
  let app: OpenCloudWebApp
  let refresh: UUID
  let isCurrent: @MainActor () -> Bool
  let didOpen: @MainActor () -> Void

  @EnvironmentObject private var store: AppStore
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.openURL) private var openURL
  @State private var discovery: (scope: Scope, status: DiscoveryStatus)?
  @State private var review: Handoff?
  @State private var opening: Handoff?
  @State private var failed = false

  private struct Scope: Equatable {
    let target: UUID
    let scene: AppLockSceneState.ID
    let sceneRevision: UUID
    let connection: UUID
    let signIn: UUID
    let refresh: UUID
  }

  private enum DiscoveryStatus: Equatable { case checking, advertised, absent, failed }

  private struct Handoff {
    let scope: Scope
    let link: PermanentLinkCopy
  }

  private var scope: Scope? {
    guard scenePhase == .active, isCurrent(), target.isCurrent(in: store), let sceneID,
      let revision = store.appLock.ownerSceneRevision(sceneID)
    else { return nil }
    return Scope(
      target: target.id, scene: sceneID, sceneRevision: revision,
      connection: store.browsingConnectionRevision, signIn: store.browserSignInRevision,
      refresh: refresh)
  }

  var body: some View {
    let discoveryScope = scope
    let openingID = opening?.link.id
    Group {
      if let scope = discoveryScope, let discovery, discovery.scope == scope {
        switch discovery.status {
        case .checking: ProgressView("Checking installed apps…")
        case .advertised: fileAction(for: scope)
        case .absent: EmptyView()
        case .failed:
          Text("Could not check this server’s apps. Check your connection and try again.")
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .task(id: discoveryScope) { await discover(discoveryScope) }
    .task(id: openingID) { await openConfirmedFile(openingID) }
    .onChange(of: discoveryScope) { _, _ in clearHandoff() }
    .onDisappear {
      clearHandoff()
      discovery = nil
    }
  }

  @ViewBuilder
  private func fileAction(for scope: Scope) -> some View {
    Section {
      if opening?.scope == scope {
        ProgressView("Preparing browser session…")
        Button("Cancel", role: .cancel) { clearHandoff() }
      } else if let review, review.scope == scope {
        Text(
          "Your browser will open the cloud file with your web account. OpenCloud may show the folder instead."
        )
        .fixedSize(horizontal: false, vertical: true)
        if app == .excalidraw || app == .drawIO {
          Text(
            "The web editor may send your drawing to an external service. Continue only if you trust your server’s editor."
          )
          .fixedSize(horizontal: false, vertical: true)
        }
        Button("Continue") {
          guard self.scope == scope, self.review?.link.id == review.link.id, opening == nil,
            review.link.isCurrent(in: store)
          else { return }
          opening = review
          self.review = nil
        }
        .accessibilityIdentifier("document-apps.file-confirm")
        Button("Cancel", role: .cancel) { clearHandoff() }
      } else {
        Button("Open file in browser") { makeReview(scope) }
          .accessibilityIdentifier("document-apps.file-open")
        if failed {
          Text("Could not open this app. Refresh and try again.")
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  private func discover(_ scope: Scope?) async {
    guard let scope, !Task.isCancelled, self.scope == scope else { return }
    discovery = (scope, .checking)
    do {
      let data = try await store.webExtensionConfiguration(target.session, in: scope.scene)
      let found = try OpenCloudWebApps(configuration: data).apps.contains(app)
      guard !Task.isCancelled, self.scope == scope else { return }
      discovery = (scope, found ? .advertised : .absent)
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled, self.scope == scope else { return }
      discovery = (scope, .failed)
    }
  }

  private func makeReview(_ scope: Scope) {
    guard self.scope == scope, opening == nil,
      discovery?.scope == scope, discovery?.status == .advertised,
      let link = PermanentLinkCopy(item: target.item, scene: scope.scene, store: store)
    else { return }
    failed = false
    review = Handoff(scope: scope, link: link)
  }

  private func openConfirmedFile(_ id: UUID?) async {
    guard let id, let request = opening, request.link.id == id, admitted(request) else { return }
    defer { if opening?.link.id == request.link.id { opening = nil } }
    do {
      let link = try await request.link.retrieve(in: store) { admitted(request) }
      guard admitted(request) else { return }
      let accepted = await withCheckedContinuation { continuation in
        guard admitted(request) else {
          continuation.resume(returning: false)
          return
        }
        openURL(link.urlForUserAction()) { continuation.resume(returning: $0) }
      }
      guard admitted(request) else { return }
      if accepted { didOpen() } else { failed = true }
    } catch is CancellationError {
      return
    } catch {
      if admitted(request) { failed = true }
    }
  }

  private func admitted(_ request: Handoff) -> Bool {
    !Task.isCancelled && scope == request.scope && opening?.link.id == request.link.id
      && discovery?.scope == request.scope && discovery?.status == .advertised
      && request.link.isCurrent(in: store)
  }

  private func clearHandoff() {
    review = nil
    opening = nil
    failed = false
  }
}
