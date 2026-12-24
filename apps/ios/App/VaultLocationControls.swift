#if RAIUN_VAULT_LINKED
  import SwiftUI

  struct VaultLocationControls: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var model: EncryptedSpaceBrowser
    let presentation: UUID
    let change: VaultLocationChange
    @FocusState private var editing: Bool

    private var title: LocalizedStringKey {
      switch change.kind {
      case .newFolder: "New folder"
      case .rename: "Rename"
      case .move: "Move within vault"
      case .trash: "Move to Raiun Trash"
      }
    }

    var body: some View {
      Section {
        if change.kind != .newFolder {
          LabeledContent("Original name") { Text(verbatim: change.original) }
        }
        if change.kind == .move || change.kind == .trash {
          LabeledContent("From") { Text(verbatim: change.sourcePath) }
        }
        LabeledContent("Destination") {
          Text(verbatim: change.kind == .trash ? "/Raiun Trash" : model.copyPath)
        }
        if change.kind == .trash {
          Text(
            "Raiun creates this folder inside the vault if needed. To recover an item, open Raiun Trash and choose Move within vault."
          )
          .font(.footnote)
        }
        if let proposal = change.review {
          LabeledContent("New name") {
            Text(verbatim: proposal.name).fixedSize(horizontal: false, vertical: true)
          }
          Text(
            "Raiun adds a unique ending. If someone makes changes at the same time, their work could still be overwritten."
          )
          .font(.footnote)
          if change.kind != .newFolder {
            Text("Saved snapshots keep the old path. Check your drafts before continuing.")
              .font(.footnote)
          }
          Button("Confirm", role: change.kind == .trash ? .destructive : nil) {
            model.applyLocationChange(proposal.id, presentation: presentation, in: store)
          }
          .accessibilityIdentifier("vault.location.confirm")
        } else if change.kind == .trash {
          if change.invalidName {
            Text("Shorten the name with Rename before moving this item to Raiun Trash.")
          } else {
            Text("Couldn’t verify the item or folder. Refresh and try again.")
          }
        } else {
          TextField(
            "New name",
            text: Binding(
              get: { change.label },
              set: { model.editLocation($0, id: change.id, presentation: presentation, in: store) })
          )
          .autocorrectionDisabled()
          .textInputAutocapitalization(.never)
          .focused($editing)
          .accessibilityIdentifier("vault.location.name")
          if change.invalidDestination {
            Text("Couldn’t verify the item or folder. Refresh and try again.").font(.footnote)
          }
          if change.invalidName {
            Text("Use a shorter, valid name and keep the file extension.")
              .font(.footnote)
          }
          if change.kind == .move && !model.canReviewLocation {
            Text("Choose a different folder in this vault.").font(.footnote)
          }
          Button(change.kind == .move ? LocalizedStringKey("Move here") : "Review") {
            editing = false
            model.reviewLocationChange(change.id, presentation: presentation, in: store)
          }
          .disabled(!model.canReviewLocation || change.label.isEmpty)
          .accessibilityIdentifier("vault.location.review")
        }
        Button("Cancel", role: .cancel) {
          model.cancelLocationChange(change.id, presentation: presentation, in: store)
        }
      } header: {
        Text(title)
      }
      .privacySensitive()
    }
  }

  struct VaultLocationNotice: View {
    let outcome: VaultLocationChange.Outcome

    var body: some View {
      switch outcome {
      case .saved: Label("Vault updated.", systemImage: "checkmark.circle")
      case .trashed: Label("Moved to Raiun Trash.", systemImage: "checkmark.circle")
      case .draftBlocked: Text("Finish or discard the encrypted draft before moving this file.")
      case .occupied: Text("A file or folder already uses this name.")
      case .failed: Text("Couldn’t verify the item or folder. Refresh and try again.")
      case .uncertain:
        Text("Raiun couldn’t confirm this change. Check both locations before trying again.")
      }
    }
  }
#endif
