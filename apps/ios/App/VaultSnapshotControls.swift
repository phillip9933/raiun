#if RAIUN_VAULT_LINKED
  import RaiunCore
  import SwiftUI

  struct VaultSnapshotControls: View {
    @ObservedObject var model: EncryptedSpaceBrowser
    let presentation: UUID
    let nested: Bool
    @EnvironmentObject private var store: AppStore
    @Environment(\.raiunSceneID) private var sceneID
    @State private var confirmation: Request?

    private struct Request: Identifiable {
      let id = UUID()
      let generation: UUID?
      let page: UUID
      let remove: Bool
      var allowOffline = false
    }

    private var saveTitle: LocalizedStringKey {
      if model.snapshot != nil { return "Replace vault snapshot" }
      return nested ? "Keep folder offline" : "Keep this vault offline"
    }

    var body: some View {
      if model.imageIsCurrent(presentation, ownerScene: sceneID, in: store) {
        if let progress = model.snapshotProgress {
          if progress.total == 0 {
            ProgressView("Checking encrypted folders…")
          } else {
            ProgressView(value: Double(progress.saved), total: Double(progress.total)) {
              Text("Saving \(progress.saved) of \(progress.total) files…")
            }
          }
          Button("Cancel download", role: .cancel) {
            model.cancelSnapshot(presentation, in: store)
          }
        } else if model.snapshotReady {
          Menu {
            if model.snapshot != nil {
              Button("Browse saved snapshot", systemImage: "folder") {
                model.browseSnapshot(presentation, ownerScene: sceneID, in: store)
              }
              Button("Allow offline unlock", systemImage: "lock.open") {
                var item = request(remove: false)
                item.allowOffline = true
                confirmation = item
              }
            }
            Button(saveTitle, systemImage: "arrow.down.circle") {
              confirmation = request(remove: false)
            }
            if model.snapshot != nil {
              Button("Remove vault snapshot", systemImage: "trash", role: .destructive) {
                confirmation = request(remove: true)
              }
            }
          } label: {
            if let snapshot = model.snapshot {
              Label(
                "Snapshot on this device · \(snapshot.count) files",
                systemImage: "folder.badge.checkmark")
            } else {
              Label(saveTitle, systemImage: "arrow.down.circle")
            }
          }
          .accessibilityIdentifier("vault.snapshot.menu")
          .alert(item: $confirmation) { current in
            if current.allowOffline, let generation = current.generation {
              return Alert(
                title: Text("Allow offline unlock for this snapshot?"),
                message: Text(
                  "This device can open the saved files with the current vault password, even if the password or cloud access changes later. Only one snapshot per sign-in can be enabled. Replacing it turns off offline unlock."
                ),
                primaryButton: .default(Text("Allow offline unlock")) {
                  model.allowOfflineUnlock(
                    presentation, generation: generation, page: current.page,
                    ownerScene: sceneID, in: store)
                },
                secondaryButton: .cancel())
            }
            let apply = {
              model.manageSnapshot(
                remove: current.remove, expected: current.generation, page: current.page,
                presentation: presentation, ownerScene: sceneID, in: store)
            }
            return Alert(
              title: current.remove
                ? Text("Remove this vault’s snapshot?") : Text("Save an encrypted snapshot?"),
              message: current.remove
                ? Text("Individual downloads and drafts will stay on this device.")
                : Text(verbatim: saveExplanation),
              primaryButton: current.remove
                ? .destructive(Text("Remove vault snapshot"), action: apply)
                : .default(Text(saveTitle), action: apply),
              secondaryButton: .cancel())
          }
        }
        if let message = model.snapshotMessage {
          Text(title(message)).font(.footnote).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("vault.snapshot.status")
        }
      }
    }

    private var saveExplanation: String {
      let scope = String(
        localized:
          "Save a snapshot of up to 128 files, 64 folders and 512 MiB. Include all subfolders and hidden files. This replaces the previous snapshot for this vault and turns off its offline unlock. Individual downloads and drafts stay separate."
      )
      let limits = String(
        localized:
          "You can browse this snapshot after unlocking the vault online. To use it without a connection, choose Allow offline unlock after saving it."
      )
      return scope + "\n\n" + limits
    }

    private func title(_ message: EncryptedSpaceBrowser.SnapshotMessage) -> LocalizedStringKey {
      switch message {
      case .saved: "Snapshot saved. Verify and unlock the vault online to open saved files."
      case .removed: "Snapshot removed."
      case .enabled: "Offline unlock is on. Open the saved copy from Settings."
      case .anotherEnabled:
        "Offline unlock is already on for another snapshot. Turn it off in Settings first."
      case .enableFailed: "Couldn’t enable offline unlock. Check access and try again."
      case .empty: "This folder has no files."
      case .tooLarge: "This folder exceeds the snapshot limits of 128 files, 64 folders or 512 MiB."
      case .unsupported:
        "Some files cannot be saved offline. Choose a smaller folder with supported files."
      case .failed: "Couldn’t save the snapshot. Check access and try again."
      case .removalFailed: "Couldn’t remove the snapshot. Check access and try again."
      case .unavailable: "Couldn’t open the vault snapshot."
      }
    }

    private func request(remove: Bool) -> Request {
      Request(
        generation: model.snapshot?.generation, page: model.offlinePageRevision, remove: remove)
    }
  }
#endif
