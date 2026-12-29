import RaiunCore
import SwiftUI

struct ReceivedShareDirectFileView: View {
  let context: AccountSearchContext
  let share: ReceivedShare

  @EnvironmentObject private var store: AppStore
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var phase
  @State private var state: LoadState = .checking
  @State private var saving: SaveSelection?
  @State private var refresh = UUID()

  private struct Access: Equatable {
    let scene: AppLockSceneState.ID
    let revision: UUID
    let connection: UUID
  }

  private struct SaveSelection: Identifiable {
    let operation: ReceivedShareTransferView.Operation
    let scene: AppLockSceneState.ID
    let admission: AppLockController.Admission
    var id: UUID { operation.id }
  }

  private struct LoadRequest: Equatable {
    let access: Access?
    let revision: UUID
  }

  private enum LoadState {
    case checking
    case verified(Access, ReceivedShareTransferFile)
    case failed(Access, LocalizedStringKey)
  }

  private var current: Access? {
    guard phase == .active, let sceneID,
      store.receivedSharesAreCurrent(context, in: sceneID),
      store.receivedShareTransfersAreAvailable,
      let revision = store.appLock.activeSceneRevision(sceneID)
    else { return nil }
    return Access(scene: sceneID, revision: revision, connection: store.browsingConnectionRevision)
  }

  var body: some View {
    let access = current
    let request = LoadRequest(access: access, revision: refresh)
    List {
      if let access {
        switch state {
        case .verified(let owner, let file) where owner == access:
          Section {
            Text(verbatim: file.name).font(.headline).fixedSize(horizontal: false, vertical: true)
            LabeledContent("Size") {
              Text(verbatim: ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
            }
          }
          Section {
            openAction(for: file)
            if OCNoteExport.OrdinaryDestination.supports(file.name) {
              Button("Save a copy to Files", systemImage: "square.and.arrow.down") {
                guard current == access, let admission = try? store.appLock.captureAdmission()
                else { return }
                saving = SaveSelection(
                  operation: .save(UUID(), file), scene: access.scene,
                  admission: admission)
              }
              .accessibilityIdentifier("received-direct-file.save")
            }
          }
        case .failed(let owner, let notice) where owner == access:
          Text(notice).fixedSize(horizontal: false, vertical: true)
          Button("Refresh", systemImage: "arrow.clockwise") {
            state = .checking
            refresh = UUID()
          }
          .accessibilityIdentifier("received-direct-file.refresh")
        default:
          ProgressView("Checking shared file…")
        }
      } else {
        Text("Shared items are unavailable.")
      }
    }
    .listStyle(.insetGrouped)
    .privacySensitive()
    .opaqueNavigationBarOnModernIOS()
    .navigationTitle(access == nil ? Text("Shared with me") : Text(verbatim: share.name))
    .navigationBarTitleDisplayMode(.inline)
    .task(id: request) { await load(request) }
    .sheet(item: $saving) { selection in
      ReceivedShareTransferView(
        operation: selection.operation, context: context, share: share, destinationName: share.name,
        owner: selection.scene, admission: selection.admission, onUploaded: {})
    }
  }

  @ViewBuilder private func openAction(for file: ReceivedShareTransferFile) -> some View {
    if file.canOpenText {
      NavigationLink {
        ReceivedShareTextPreviewView(
          context: context, share: share, source: .direct(file), filename: file.name)
      } label: {
        Label("Open file", systemImage: "doc.text")
      }
    } else if file.canOpenImage {
      NavigationLink {
        ReceivedShareImagePreviewView(
          context: context, share: share, source: .direct(file), filename: file.name)
      } label: {
        Label("Open file", systemImage: "photo")
      }
    } else if ReceivedSharePDFPreviewView.canOpen(file) {
      NavigationLink {
        ReceivedSharePDFPreviewView(context: context, share: share, file: file)
      } label: {
        Label("Open file", systemImage: "doc.richtext")
      }
    }
  }

  private func load(_ request: LoadRequest) async {
    guard !Task.isCancelled, request.access == current, request.revision == refresh else { return }
    state = .checking
    guard let access = request.access else { return }
    do {
      let file = try await store.prepareDirectReceivedFile(
        share, context: context, scene: access.scene, revision: access.revision)
      guard !Task.isCancelled, current == access, request.revision == refresh else { return }
      state = .verified(access, file)
    } catch {
      guard !Task.isCancelled, current == access, request.revision == refresh else { return }
      let notice =
        if case CloudError.responseTooLarge = error {
          LocalizedStringKey("This shared file exceeds the supported size.")
        } else {
          receivedShareTransferNotice(error)
            ?? "The server did not provide enough information to verify this shared file."
        }
      state = .failed(access, notice)
    }
  }
}
