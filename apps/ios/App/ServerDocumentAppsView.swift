import RaiunCore
import SwiftUI

struct ServerDocumentAppsView: View {
  @Environment(\.raiunTheme) private var theme
  let target: FileActionsTarget
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.openURL) private var openURL
  @State private var catalog: ServerDocumentAppCatalog?
  @State private var selection: ServerDocumentApp?
  @State private var failure: String?
  @State private var task: Task<Void, Never>?
  @State private var ticket = UUID()
  @State private var webDiscoveryRevision = UUID()
  @State private var exited = false

  private var current: Bool { store.serverDocumentAppsTargetIsCurrent(target) }
  private var ready: Bool { current && scenePhase == .active && !exited }

  var body: some View {
    NavigationStack {
      List {
        if ready {
          Section {
            Text(verbatim: target.item.name).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: target.session.account.displayName).fixedSize(
              horizontal: false, vertical: true)
            Text(verbatim: target.session.account.server.host ?? "")
              .font(.caption).foregroundStyle(theme.mutedText)
            Text(verbatim: target.space.name).fixedSize(horizontal: false, vertical: true)
          }
          if selection == nil,
            FileThumbnailClient.supportsDrawingPreview(target.item, in: target.space)
          {
            ServerDrawingPreview(
              target: target, refresh: webDiscoveryRevision,
              isCurrent: { ready && selection == nil })
          }
          if selection == nil, let webApp = OpenCloudWebApp.forFile(target.item.name),
            PermanentLinkCopy.supports(target.item, space: target.space)
          {
            ServerWebFileAction(
              target: target, app: webApp, refresh: webDiscoveryRevision,
              isCurrent: { ready && selection == nil }, didOpen: close)
          }
          if task != nil {
            if failure == nil {
              ProgressView(
                selection == nil ? "Checking document apps…" : "Preparing browser session…")
              Button("Cancel", role: .cancel) { cancel() }
            } else {
              ProgressView("Finishing cancellation…")
            }
          } else if let failure {
            Text(verbatim: failure).fixedSize(horizontal: false, vertical: true)
          } else if let selection {
            Section {
              Text(verbatim: selection.name).font(.headline)
                .fixedSize(horizontal: false, vertical: true)
              Text(
                "Your browser will open the current server file. The server controls editing access."
              )
              .fixedSize(horizontal: false, vertical: true)
              Button("Open in browser") { prepare(selection) }
                .accessibilityIdentifier("document-apps.open")
              Button("Choose a different app") { self.selection = nil }
            } header: {
              Text("Review browser handoff")
            }
          } else if let catalog {
            if catalog.choices.isEmpty {
              if OpenCloudWebApp.forFile(target.item.name) != nil {
                Text("No additional document providers were found.")
                  .fixedSize(horizontal: false, vertical: true)
              } else {
                Text("The server reported no apps for this file type.")
                  .fixedSize(horizontal: false, vertical: true)
              }
            }
            ForEach(catalog.choices) { app in
              Button {
                selection = app
              } label: {
                Label {
                  VStack(alignment: .leading) {
                    Text(verbatim: app.name).fixedSize(horizontal: false, vertical: true)
                    if app.isDefault { Text("Server default").font(.caption) }
                  }
                } icon: {
                  Image(systemName: "safari")
                }
              }
            }
          }
        }
      }
      .navigationTitle("Open in web app")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close", action: close) }
        ToolbarItem(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise") {
            webDiscoveryRevision = UUID()
            load()
          }
          .disabled(!ready || task != nil)
        }
      }
    }
    .task(id: scenePhase) {
      if ready && task == nil && catalog == nil && failure == nil { load() }
    }
    .onChange(of: current) { _, valid in if !valid { close() } }
    .onChange(of: scenePhase) { _, phase in if phase != .active { close() } }
    .onDisappear { invalidate() }
  }

  private func load() {
    guard ready, task == nil else { return }
    catalog = nil
    selection = nil
    failure = nil
    let attempt = UUID()
    ticket = attempt
    task = Task {
      defer { if ticket == attempt { task = nil } }
      do {
        let found = try await store.serverDocumentChoices(target) { admitted(attempt) }
        if admitted(attempt) { catalog = found }
      } catch {
        if admitted(attempt) { failure = Self.message(error) }
      }
    }
  }

  private func prepare(_ app: ServerDocumentApp) {
    guard ready, task == nil, let catalog, selection?.id == app.id else { return }
    self.catalog = nil
    let attempt = UUID()
    ticket = attempt
    task = Task {
      defer { if ticket == attempt { task = nil } }
      do {
        let address = try await store.serverDocumentBrowserURL(
          app, catalog: catalog, target: target
        ) {
          admitted(attempt)
        }
        guard admitted(attempt) else { return }
        let accepted = await withCheckedContinuation { continuation in
          openURL(address) { continuation.resume(returning: $0) }
        }
        guard admitted(attempt) else { return }
        if accepted {
          close()
        } else {
          selection = nil
          failure = "The browser could not open the server address. Refresh before trying again."
        }
      } catch {
        if admitted(attempt) {
          selection = nil
          failure = Self.message(error)
        }
      }
    }
  }

  private func admitted(_ attempt: UUID) -> Bool {
    ready && ticket == attempt && !Task.isCancelled
  }

  private func cancel() {
    let grantWasRequested = selection != nil
    task?.cancel()
    catalog = nil
    selection = nil
    failure =
      grantWasRequested
      ? ServerDocumentAppError.outcomeUncertain.localizedDescription
      : "The check was cancelled. Refresh to check server apps again."
  }

  private func invalidate() {
    exited = true
    cancel()
    failure = nil
  }

  private func close() {
    invalidate()
    dismiss()
  }

  private static func message(_ error: Error) -> String {
    if let error = error as? ServerDocumentAppError { return error.localizedDescription }
    if let error = error as? CloudError { return error.localizedDescription }
    return "The server document app could not be checked. Refresh and try again."
  }
}
