import CoreFoundation
import Foundation
import RaiunCore
import SwiftUI

struct ReceivedSharePDFPreviewView: View {
  let context: AccountSearchContext
  let share: ReceivedShare
  let file: ReceivedShareTransferFile

  static func canOpen(_ file: ReceivedShareTransferFile) -> Bool {
    #if RAIUN_VAULT_LINKED
      file.canOpenPDF
    #else
      false
    #endif
  }

  #if RAIUN_VAULT_LINKED
    @EnvironmentObject private var store: AppStore
    @Environment(\.raiunSceneID) private var sceneID
    @Environment(\.scenePhase) private var phase
    @State private var bytes: Data?
    @State private var attempted = false
    @State private var pageNumber = 1
    @State private var rendered: RenderedPage?
    @State private var failure: LocalizedStringKey?

    private struct RenderedPage: @unchecked Sendable {
      let bitmap: CGImage
      let count: Int
    }

    private var revision: UUID? {
      guard phase == .active, let sceneID,
        store.receivedSharesAreCurrent(context, in: sceneID)
          && store.receivedShareTransfersAreAvailable
      else { return nil }
      return store.appLock.activeSceneRevision(sceneID)
    }

    var body: some View {
      let ownerRevision = revision
      Group {
        if ownerRevision == nil {
          Text("Shared items are unavailable.")
        } else if let failure {
          Text(failure).fixedSize(horizontal: false, vertical: true)
        } else if let rendered {
          ScrollView {
            Image(decorative: rendered.bitmap, scale: 1)
              .resizable().scaledToFit().padding()
              .accessibilityLabel("Page \(pageNumber) of \(rendered.count)")
          }
          HStack {
            Button("Previous page", systemImage: "chevron.left") { turnPage(-1) }
              .disabled(pageNumber == 1)
            Button("Next page", systemImage: "chevron.right") { turnPage(1) }
              .disabled(pageNumber == rendered.count)
          }
          .labelStyle(.iconOnly)
          .padding()
        } else {
          ProgressView("Opening PDF…")
        }
      }
      .privacySensitive()
      .navigationTitle(ownerRevision == nil ? Text("Shared with me") : Text(verbatim: file.name))
      .navigationBarTitleDisplayMode(.inline)
      .task(id: ownerRevision) {
        guard let ownerRevision, let sceneID, !attempted else { return }
        attempted = true
        await load(sceneID, revision: ownerRevision)
      }
      .task(id: pageNumber) {
        if let ownerRevision, let bytes { await render(bytes, revision: ownerRevision) }
      }
      .onChange(of: ownerRevision) { previous, current in
        if previous != nil, previous != current { clear() }
      }
      .onDisappear(perform: clear)
    }

    private func load(_ scene: AppLockSceneState.ID, revision expected: UUID) async {
      do {
        let data = try await store.readReceivedShareCopy(
          file, share: share, context: context, scene: scene, revision: expected)
        guard !Task.isCancelled, revision == expected else { return }
        bytes = data
        await render(data, revision: expected)
      } catch {
        guard !Task.isCancelled, revision == expected else { return }
        failure = receivedShareTransferNotice(error) ?? "The shared file could not be opened."
      }
    }

    private func render(_ data: Data, revision expected: UUID) async {
      let page = pageNumber
      let worker = Task.detached(priority: .userInitiated) {
        VaultPDFPage.renderPDFData(data as CFData, pageNumber: page).map {
          RenderedPage(bitmap: $0.bitmap, count: $0.pageCount)
        }
      }
      let result = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
      guard !Task.isCancelled, revision == expected, pageNumber == page else { return }
      rendered = result
      if result == nil { failure = "The shared file could not be opened." }
    }

    private func turnPage(_ delta: Int) {
      rendered = nil
      pageNumber += delta
    }

    private func clear() {
      bytes = nil
      rendered = nil
      failure = "Shared items are unavailable."
    }
  #else
    var body: some View { Text("Shared items are unavailable.") }
  #endif
}
