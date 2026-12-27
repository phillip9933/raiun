import RaiunCore
import SwiftUI

struct WorkflowFolderControls: View {
  let context: AccountSearchContext
  let canBindCurrentFolder: Bool
  let onOpen: @MainActor () -> Void
  let onScan: @MainActor (ChosenScanDestination) -> Void
  var takeScanShortcut: @MainActor () -> Bool = { false }
  var scanReady = false

  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var phase
  @Environment(\.raiunSceneID) private var scene
  @State private var access: WorkflowFolderAccess?
  @State private var bindings: [WorkflowFolderBinding.Role: WorkflowFolderBinding] = [:]
  private struct FolderSelection: Identifiable {
    let id = UUID()
    let scope: ScanDestinationScope
    let role: WorkflowFolderBinding.Role
  }
  @State private var picking: FolderSelection?
  @State private var proposal: WorkflowFolderProposal?
  @State private var operation: Operation?
  @State private var failure: Failure?

  private struct Request: Equatable {
    let scene: AppLockSceneState.ID
    let revision: UUID
    let connection: UUID
    let signIn: UUID
  }

  private struct Operation: Identifiable {
    enum Action {
      case save(WorkflowFolderProposal)
      case open(WorkflowFolderBinding)
      case scan(WorkflowFolderBinding)
    }
    let id = UUID()
    let action: Action
  }

  private enum Failure { case inaccessible, notWritable, storage }

  private var request: Request? {
    guard phase == .active, let scene, store.serverConnectionIsCurrent(context, in: scene),
      let revision = store.appLock.ownerSceneRevision(scene)
    else { return nil }
    return Request(
      scene: scene, revision: revision, connection: store.browsingConnectionRevision,
      signIn: store.browserSignInRevision)
  }

  private var current: WorkflowFolderAccess? {
    guard request != nil, let access, store.workflowFolderAccessIsCurrent(access) else {
      return nil
    }
    return access
  }

  private var canChooseFolder: Bool {
    canBindCurrentFolder && store.folderSignInFailure == nil
      && store.folderDestination().map({ store.scanSpaceIsCurrent($0.space) }) == true
  }

  var body: some View {
    let currentRequest = request
    Group {
      if let current {
        if let proposal {
          confirmation(proposal)
        } else {
          folder(.inbox, access: current)
          folder(.documents, access: current)
          if bindings[.inbox] != nil || canChooseFolder {
            WorkflowProcessingEntry(
              access: current, inbox: bindings[.inbox], documents: bindings[.documents]
            )
            .disabled(operation != nil)
          }
          if bindings[.inbox] == nil {
            Text("Choose the Inbox used by Document Workflow. It must allow new files.")
              .font(.subheadline).foregroundStyle(.secondary)
          }
        }
      }
      if operation != nil && currentRequest != nil {
        ProgressView("Checking folder…")
      }
      if let failure, currentRequest != nil {
        switch failure {
        case .inaccessible:
          Text(
            "Could not verify the saved folder. Check your connection and folder access, or choose it again."
          )
        case .notWritable:
          Text("This folder does not allow new files. Choose a writable folder.")
        case .storage:
          Text("Raiun could not read the Workflow folder choices on this device.")
        }
      }
    }
    .sheet(item: $picking) { selection in
      ScanDestinationPicker(scope: selection.scope, mode: .sync) { choice in
        defer { picking = nil }
        guard picking?.id == selection.id, let current, choice.scope.id == selection.scope.id else {
          return
        }
        do {
          proposal = try store.proposeWorkflowFolder(
            selection.role, access: current, choice: choice)
          failure = nil
        } catch {
          failure = .inaccessible
        }
      }
    }
    .task(id: currentRequest) {
      load(currentRequest)
      launchRequestedScan()
    }
    .onChange(of: scanReady) { _, _ in launchRequestedScan() }
    .task(id: operation?.id) {
      guard let operation, let current, let currentRequest else { return }
      await run(operation, access: current, request: currentRequest)
    }
  }

  @ViewBuilder
  private func folder(_ role: WorkflowFolderBinding.Role, access: WorkflowFolderAccess) -> some View
  {
    let folderTitle: LocalizedStringKey = role == .inbox ? "Inbox folder" : "Documents folder"
    let openTitle: LocalizedStringKey =
      role == .inbox ? "Open Inbox folder" : "Open Documents folder"
    let setTitle: LocalizedStringKey =
      role == .inbox ? "Use current folder as Inbox" : "Use current folder as Documents"
    if bindings[role] == nil { Text(folderTitle).font(.headline) }
    if let binding = bindings[role] {
      LabeledContent(folderTitle) {
        Text(verbatim: binding.space.destinationLabel(for: binding.folder))
          .fixedSize(horizontal: false, vertical: true)
      }
      Button(openTitle, systemImage: "folder") {
        start(.open(binding))
      }
      .disabled(operation != nil)
      if role == .inbox {
        Button("Scan to Inbox", systemImage: "doc.viewfinder") { start(.scan(binding)) }
          .disabled(operation != nil)
      }
    }
    let chooseTitle: LocalizedStringKey = bindings[role] == nil ? "Choose folder" : "Change folder"
    Button(chooseTitle, systemImage: "folder") {
      do {
        picking = FolderSelection(scope: try store.workflowPickerScope(access), role: role)
        failure = nil
      } catch {
        failure = .inaccessible
      }
    }
    .accessibilityLabel(Text("\(Text(chooseTitle)) · \(Text(folderTitle))"))
    .disabled(operation != nil)
    if canChooseFolder {
      Button(setTitle, systemImage: "folder.badge.gearshape") {
        failure = nil
        do {
          proposal = try store.proposeWorkflowFolder(role, access: access)
        } catch {
          failure = .inaccessible
        }
      }
      .disabled(operation != nil)
    }
  }

  private func confirmation(_ proposal: WorkflowFolderProposal) -> some View {
    let binding = proposal.binding
    let title: LocalizedStringKey =
      binding.role == .inbox ? "Confirm Inbox folder" : "Confirm Documents folder"
    return Group {
      Text(title)
        .font(.headline)
      destination("Account", value: context.account.displayName)
      destination("Server", value: binding.server.absoluteString)
      destination("Space", value: binding.space.name)
      destination("Folder", value: binding.space.destinationLabel(for: binding.folder))
      Text(
        "This choice is saved on this device. Check that the folder matches your Workflow setup."
      )
      .font(.subheadline).foregroundStyle(.secondary)
      Button("Save folder choice") { start(.save(proposal)) }
        .disabled(operation != nil || current == nil)
      Button("Cancel", role: .cancel) {
        operation = nil
        self.proposal = nil
        failure = nil
      }
    }
  }

  private func destination(_ title: LocalizedStringKey, value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(.subheadline)
      Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
  }

  private func launchRequestedScan() {
    guard current != nil, scanReady, operation == nil, proposal == nil, takeScanShortcut() else {
      return
    }
    guard let inbox = bindings[.inbox] else { return }
    start(.scan(inbox))
  }

  private func start(_ action: Operation.Action) {
    guard operation == nil else { return }
    failure = nil
    operation = Operation(action: action)
  }

  private func load(_ request: Request?) {
    guard request == self.request else { return }
    bindings = [:]
    picking = nil
    proposal = nil
    operation = nil
    failure = nil
    access = nil
    guard let request else { return }
    do {
      let admitted = try store.workflowFolderAccess(context, in: request.scene)
      bindings = try store.workflowFolderBindings(admitted)
      access = admitted
    } catch is CancellationError {
      return
    } catch {
      failure = .storage
    }
  }

  private func run(_ operation: Operation, access: WorkflowFolderAccess, request: Request) async {
    defer { if operation.id == self.operation?.id { self.operation = nil } }
    do {
      switch operation.action {
      case .save(let proposal):
        try await store.saveWorkflowFolder(proposal, access: access)
        guard admitted(operation, request: request) else { return }
        bindings = try store.workflowFolderBindings(access)
        self.proposal = nil
      case .open(let binding):
        try await store.openWorkflowFolder(binding, access: access)
        // Installing the folder advances the browser generation synchronously.
        onOpen()
      case .scan(let binding):
        let scan = try await store.prepareWorkflowScan(binding, access: access)
        guard admitted(operation, request: request) else { return }
        onScan(try store.chooseWorkflowScanDestination(scan))
      }
    } catch {
      guard admitted(operation, request: request) else { return }
      failure = error as? WorkflowFolderError == .notWritable ? .notWritable : .inaccessible
    }
  }

  private func admitted(_ operation: Operation, request: Request) -> Bool {
    !Task.isCancelled && self.operation?.id == operation.id && self.request == request
  }
}
