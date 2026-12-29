import RaiunCore
import SwiftUI

@MainActor
struct ExistingDocumentDraftRows: View {
  let access: NewTextDraftAccess
  let inventory: ExistingDocumentDraftInventory?
  let failed: Bool
  let openDraftFolder: (() -> Void)?
  let refresh: () -> Void
  let resume: (ExistingDocumentDraftSummary) -> Void

  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @State private var request: Task<Void, Never>?
  @State private var openFailed = false

  var body: some View {
    rows.onDisappear { request?.cancel() }
  }

  @ViewBuilder private var rows: some View {
    if store.isLocalTextDraftAccessCurrent(access) {
      if failed {
        Section {
          Text("Drafts for existing files could not be read.")
          Button("Retry", action: refresh)
        }
      }
      if let inventory, !inventory.drafts.isEmpty || inventory.hasSkippedRecords {
        Section {
          ForEach(inventory.drafts) { summary in
            Button {
              resume(summary)
            } label: {
              VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: summary.filename)
                  .foregroundStyle(.primary)
                Text(verbatim: summary.space.name + " · " + summary.folder)
                  .foregroundStyle(.secondary)
                Text(kind(summary.kind))
                Text(summary.editedAt, style: .relative)
                if let transfer = transfer(for: summary) {
                  Text("Previous upload")
                  Text(ExistingEditorTransferDetails.status(transfer.status))
                }
              }
              .font(.subheadline)
              .accessibilityElement(children: .combine)
            }
            .disabled(request != nil)
            .accessibilityHint("Open draft")
            if openDraftFolder != nil {
              Button {
                open(summary)
              } label: {
                Label("Show original folder", systemImage: "folder")
              }
              .disabled(request != nil)
              .accessibilityHint("Shows the original folder in Files")
            }
          }
          if request != nil { ProgressView("Checking the original folder…") }
          if openFailed {
            Text("The original folder could not be opened. The draft is still saved.")
          }
          if inventory.hasSkippedRecords { Text("Some drafts could not be listed.") }
        } header: {
          Text("Edits to existing files")
        } footer: {
          Text(
            "Edit drafts offline. To compare or upload, open the original file in Files when online."
          )
        }
      }
    }
  }

  private func kind(_ kind: NewTextDraftKind) -> LocalizedStringKey {
    switch kind {
    case .plainText: "Text draft"
    case .markdown: "Markdown draft"
    case .openCloudNote: "OpenCloud note draft"
    }
  }

  private func transfer(for summary: ExistingDocumentDraftSummary) -> TransferEntry? {
    guard let transferID = summary.transferID, let accountID = store.selectedAccount?.id else {
      return nil
    }
    return library.transfers.first {
      $0.id == transferID && $0.accountID == accountID
        && $0.item.url.absoluteString.utf8.elementsEqual(summary.originalURL.absoluteString.utf8)
    }
  }

  private func open(_ summary: ExistingDocumentDraftSummary) {
    guard request == nil, let openDraftFolder, store.isLocalTextDraftAccessCurrent(access) else {
      return
    }
    openFailed = false
    request = Task {
      defer { request = nil }
      do {
        try await store.showExistingDocumentDraftFolder(summary, access: access)
        openDraftFolder()
      } catch is CancellationError {
        return
      } catch {
        if store.isLocalTextDraftAccessCurrent(access) { openFailed = true }
      }
    }
  }
}
