import Foundation
import RaiunCore
import SwiftUI

/// A user-initiated check of this server's public Web configuration.
struct OpenCloudAppsView: View {
  let context: AccountSearchContext
  var scanShortcutID: UUID? = nil
  let canBindCurrentFolder: Bool
  let onWorkflowFolderOpened: @MainActor () -> Void
  let onFolderTool: @MainActor (NativeFolderRequest) -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @Environment(\.scenePhase) private var phase
  @Environment(\.raiunSceneID) private var scene
  @Environment(\.raiunTheme) private var theme
  @State private var refresh = UUID()
  @State private var result: Discovery?
  @State private var launchFailed = false
  @State private var consumedScan: UUID?
  @State private var workflowScan: ChosenScanDestination?
  @State private var submittedScan = false
  @State private var scanTransfer: String?
  @State private var showScanTransfer = false
  @State private var notes: NotesPresentation?
  @State private var publicForm: PublicFormResponseSession?
  @State private var formDeliveryPending = false

  private struct NotesPresentation: Identifiable {
    let id = UUID()
    let session: CompanionNotesSession
  }

  private struct Request: Equatable {
    let scene: AppLockSceneState.ID
    let revision: UUID
    let connection: UUID
    let signIn: UUID
    let refresh: UUID
  }

  private struct Discovery {
    let request: Request
    let catalog: OpenCloudWebApps?
    var workflowReady: Bool?
  }

  private var request: Request? {
    guard phase == .active, let scene, store.serverConnectionIsCurrent(context, in: scene),
      let revision = store.appLock.ownerSceneRevision(scene)
    else { return nil }
    return Request(
      scene: scene, revision: revision, connection: store.browsingConnectionRevision,
      signIn: store.browserSignInRevision, refresh: refresh)
  }

  var body: some View {
    let current = request
    NavigationStack {
      List {
        if let current {
          if canBindCurrentFolder, let destination = store.folderDestination() {
            NativeFolderTools(destination: destination) { selection in
              guard request == current, store.folderDestinationIsCurrent(selection.destination)
              else {
                return
              }
              onFolderTool(selection)
            }
          }
          Section("Server apps") {
            Text(verbatim: context.account.displayName).font(.headline)
            Text(verbatim: context.account.server.host ?? "").foregroundStyle(theme.mutedText)
            Text(
              "Links with an arrow open in your browser. Check which account is signed in there."
            )
            .font(.subheadline).fixedSize(horizontal: false, vertical: true)
          }
          if formDeliveryPending, publicForm == nil {
            Section {
              Text(
                "Raiun couldn’t confirm delivery. Check with the form owner before trying again."
              )
              Button("Dismiss") { formDeliveryPending = false }
            }
          }
          if launchFailed {
            Text("Could not open this app. Refresh and try again.")
          }
          if let result, result.request == current {
            if let catalog = result.catalog {
              if catalog.apps.isEmpty {
                Text("This server did not list any supported apps.")
              } else {
                availableApps(catalog, status: result)
              }
            } else {
              Text("Could not check this server’s apps. Check your connection and try again.")
            }
          } else {
            ProgressView("Checking installed apps…")
          }
        }
      }
      .navigationTitle("OpenCloud apps")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
        ToolbarItem(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise") { refresh = UUID() }
            .disabled(current == nil)
        }
      }
    }
    .fullScreenCover(item: $workflowScan) { destination in
      DocumentScanView(workflowDestination: destination) { id in
        guard request != nil, store.searchContextIsCurrent(context) else { return }
        scanTransfer = id
        submittedScan = true
      }
    }
    .sheet(isPresented: $showScanTransfer) {
      if let scanTransfer {
        ExistingEditorTransferDetails(
          transferID: scanTransfer, accountID: context.account.id,
          isCurrent: { request != nil && store.searchContextIsCurrent(context) })
      }
    }
    .sheet(item: $notes) { CompanionNotesView(session: $0.session) }
    .sheet(item: $publicForm) {
      PublicFormResponseView(session: $0, deliveryPending: $formDeliveryPending)
    }
    .privacySensitive()
    .task(id: current) { await discover(current) }
    .onChange(of: store.searchContextIsCurrent(context)) { _, valid in
      if !valid { dismiss() }
    }
  }

  @ViewBuilder
  private func availableApps(_ catalog: OpenCloudWebApps, status: Discovery) -> some View {
    if catalog.apps.contains(.workflow) {
      Section("Document Workflow") {
        if let ready = status.workflowReady {
          if ready {
            Text("The document service is available.").foregroundStyle(theme.mutedText)
          } else {
            Text("The document service could not be verified. Check the Inbox in your browser.")
          }
        } else {
          ProgressView("Checking installed apps…")
        }
        if submittedScan, request == status.request {
          if let scanTransfer {
            EditorTransferInlineStatus(
              transferID: scanTransfer, accountID: context.account.id, result: nil)
            Button("View transfer") { showScanTransfer = true }
          }
          Text("After the upload finishes, open Processing & review to find your scan.").font(
            .subheadline
          ).foregroundStyle(theme.mutedText)
        }
        WorkflowFolderControls(
          context: context, canBindCurrentFolder: canBindCurrentFolder,
          onOpen: onWorkflowFolderOpened,
          onScan: {
            submittedScan = false
            scanTransfer = nil
            workflowScan = $0
          },
          takeScanShortcut: {
            guard let scanShortcutID, consumedScan != scanShortcutID, status.workflowReady == true,
              request == status.request
            else { return false }
            consumedScan = scanShortcutID
            return true
          }, scanReady: status.workflowReady == true && scanShortcutID != nil)
        webButton("Inbox", .inbox, status)
        webButton("Documents", .documents, status)
        webButton("Activity", .activity, status)
      }
    }
    if catalog.apps.contains(.notes) {
      Section {
        Button("Server Notes", systemImage: "note.text") {
          guard request == status.request else { return }
          do {
            let session = try store.companionNotesSession(context, in: status.request.scene)
            notes = NotesPresentation(session: session)
          } catch {
            launchFailed = true
          }
        }
        webButton("Notes in browser", .notes, status)
      }
    }
    if catalog.apps.contains(.duplicates) { webButton("Duplicate Files", .duplicates, status) }
    if catalog.apps.contains(.forms) {
      Section("Forms") {
        Button("Answer a form", systemImage: "list.bullet.clipboard") {
          guard request == status.request else { return }
          do {
            publicForm = try PublicFormResponseSession(
              store: store, context: context, scene: status.request.scene)
            launchFailed = false
          } catch {
            launchFailed = true
          }
        }
        .disabled(formDeliveryPending)
      }
    }
    let fileApps = catalog.apps.filter { !$0.extensions.isEmpty }
    if !fileApps.isEmpty {
      Section("File apps") {
        Text(
          "Open a file’s action menu and choose Open in web app. OpenCloud chooses the default web app for that file."
        )
        .font(.subheadline).fixedSize(horizontal: false, vertical: true)
        fileRow("Archive", apps: fileApps.filter { $0 == .archive })
        fileRow("Forms", apps: fileApps.filter { $0 == .forms })
        fileRow("Drawings", apps: fileApps.filter { $0 == .excalidraw || $0 == .drawIO })
      }
    }
  }

  @ViewBuilder
  private func fileRow(_ title: LocalizedStringKey, apps: [OpenCloudWebApp]) -> some View {
    if !apps.isEmpty {
      LabeledContent(title) {
        Text(verbatim: apps.flatMap(\.extensions).map { "." + $0 }.joined(separator: ", "))
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func webButton(
    _ title: LocalizedStringKey, _ route: WebAppDestination, _ status: Discovery
  )
    -> some View
  {
    Button {
      guard request == status.request, let catalog = status.catalog else { return }
      do {
        let target = try catalog.destination(route, on: context.account.server)
        launchFailed = false
        openURL(target) { accepted in
          Task { @MainActor in
            if request == status.request { launchFailed = !accepted }
          }
        }
      } catch {
        launchFailed = true
      }
    } label: {
      Label(title, systemImage: "arrow.up.right.square")
    }
    .accessibilityHint("Open in browser")
  }

  private func discover(_ current: Request?) async {
    result = nil
    launchFailed = false
    guard let current else { return }
    do {
      let data = try await store.webExtensionConfiguration(context, in: current.scene)
      let catalog = try OpenCloudWebApps(configuration: data)
      guard request == current, !Task.isCancelled else { return }
      result = Discovery(request: current, catalog: catalog)
      if catalog.apps.contains(.workflow) {
        // The extension and its companion can be installed independently.
        let ready = try? await store.documentWorkflowReady(context, in: current.scene)
        guard request == current, !Task.isCancelled else { return }
        result?.workflowReady = ready == true
      }
    } catch {
      if request == current && !Task.isCancelled {
        result = Discovery(request: current, catalog: nil)
      }
    }
  }
}
