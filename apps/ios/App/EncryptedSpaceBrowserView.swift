#if RAIUN_VAULT_LINKED
  import SwiftUI

  struct EncryptedSpaceBrowserView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: EncryptedSpaceBrowser
    let presentation: EncryptedSpaceBrowser.Presentation

    var body: some View {
      NavigationStack {
        Group {
          if scenePhase == .active {
            content
          } else {
            Text("Encrypted Spaces closed")
          }
        }
        .navigationTitle("Encrypted Spaces")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Close") {
              model.revoke(presentation.id)
              dismiss()
            }
          }
        }
        .privacySensitive()
      }
      .interactiveDismissDisabled()
      .onChange(of: scenePhase) { _, phase in
        if phase != .active { model.revoke(presentation.id) }
      }
      .onDisappear { model.revoke(presentation.id) }
    }

    @ViewBuilder private var content: some View {
      switch model.state(for: presentation.id, in: store) {
      case .closed:
        Text("Encrypted Spaces closed")
      case .loading:
        ProgressView("Checking encrypted Space")
      case .unavailable:
        VStack(spacing: 16) {
          ContentUnavailableView("Encrypted Space unavailable", systemImage: "lock")
          Button("Reload Spaces") { model.loadInventory(presentation.id, in: store) }
        }
      case .inventory(let rows):
        if rows.isEmpty {
          ContentUnavailableView("No encrypted Spaces", systemImage: "lock")
        } else {
          List(rows) { row in
            Button {
              model.prepare(row.id, presentation: presentation.id, in: store)
            } label: {
              Label { Text(verbatim: row.name) } icon: { Image(systemName: "lock") }
            }
          }
        }
      case .password(let space, let rejected):
        Form {
          Section {
            Text(verbatim: space)
            SecureField(
              "Vault password",
              text: Binding(
                get: { model.enteredPassword(for: presentation.id, in: store) },
                set: { model.editPassword($0, presentation: presentation.id, in: store) }))
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .privacySensitive()
            if rejected { Text("The password or vault proof could not be verified.") }
            Button("Unlock") { model.unlock(presentation.id, in: store) }
              .disabled(model.enteredPassword(for: presentation.id, in: store).isEmpty)
          }
          Button("Back to Spaces") { model.loadInventory(presentation.id, in: store) }
        }
      case .directory(let rows, let nested):
        List {
          if nested {
            Button("Parent folder", systemImage: "arrow.up") {
              model.up(presentation.id, in: store)
            }
          }
          if rows.isEmpty { Text("This folder is empty") }
          ForEach(rows) { row in
            if row.isFolder {
              Button {
                model.enter(row.id, presentation: presentation.id, in: store)
              } label: {
                Label { Text(verbatim: row.name) } icon: { Image(systemName: "folder") }
              }
            } else {
              Label { Text(verbatim: row.name) } icon: { Image(systemName: "doc") }
            }
          }
        }
      }
    }
  }
#endif
