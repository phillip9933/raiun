#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore
  import SwiftUI

  extension AppStore {
    var allowsVaultCloudCopy: Bool {
      !isUITest && browsingCertificate == nil && browsingWiFiRoute == nil
        && !browsingDisallowsCellular
    }
  }

  struct VaultCloudImport: Sendable {
    let source: VaultCloudCopy.Source
    let folder: ChosenScanDestination
  }

  struct VaultCloudExport: Sendable {
    let copy: VaultCloudCopy.Export
    let folder: ChosenScanDestination
  }

  /// The modal owns only a review. The vault owns the transfer, the current route
  /// and the protected staging slot even if this modal disappears.
  @MainActor
  struct VaultCloudCopyView: View {
    enum Direction {
      case intoVault((VaultCloudImport) -> Void)
      case outOfVault(VaultCloudCopy.Export, (VaultCloudExport) -> Void)
    }

    @ObservedObject var model: EncryptedSpaceBrowser
    let presentation: UUID
    let direction: Direction
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.raiunSceneID) private var scene
    @State private var picker: ScanDestinationScope?
    @State private var folder: ChosenScanDestination?
    @State private var sources: [VaultCloudCopy.Source]?
    @State private var failed = false
    @State private var committed = false

    private var current: Bool {
      store.allowsVaultCloudCopy && model.imageIsCurrent(presentation, ownerScene: scene, in: store)
    }

    var body: some View {
      NavigationStack {
        List {
          if current && !committed {
            Section {
              Text(verbatim: store.selectedAccount?.displayName ?? "")
              Label {
                Text(verbatim: model.copyPath)
              } icon: {
                Image(systemName: "lock")
              }
              if let folder {
                Text(verbatim: folder.target.space.destinationLabel(for: folder.target.folder))
                  .font(.subheadline)
              }
              Button("Choose cloud folder") {
                guard let scene, current else { return }
                do {
                  picker = try store.cameraBackupDestinationScope(scene: scene)
                } catch { failed = true }
              }
            }
            details
            if failed { Text("Cloud folder is unavailable.") }
          }
        }
        .navigationTitle("Copy")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
        .sheet(item: $picker) { scope in
          ScanDestinationPicker(scope: scope, mode: .sync) { choice in
            guard current, picker?.id == scope.id, valid(choice) else { return }
            sources = nil
            failed = false
            folder = choice
          }
        }
      }
      .task(id: folder?.id) { await load() }
      .onChange(of: current, initial: true) { _, allowed in if !allowed { dismiss() } }
      .privacySensitive()
    }

    @ViewBuilder private var details: some View {
      switch direction {
      case .outOfVault(let copy, let submit):
        Section {
          Text(verbatim: copy.original)
          Text(verbatim: copy.filename).font(.headline)
          Text(
            "Anyone with access to the destination can read this unencrypted copy. The original stays in the vault."
          )
          Text(
            "Raiun adds a unique ending. If someone makes changes at the same time, their work could still be overwritten."
          )
          if let folder {
            Button("Save unencrypted copy") {
              guard valid(folder) else {
                failed = true
                return
              }
              committed = true
              dismiss()
              submit(VaultCloudExport(copy: copy, folder: folder))
            }
            .buttonStyle(.borderedProminent)
          }
        }
      case .intoVault(let submit):
        Section {
          Text(
            "Choose a file up to 16 MiB. Review the encrypted copy before uploading. The original stays in its folder."
          )
          if let folder, !failed {
            if let sources {
              if sources.isEmpty { Text("No eligible files in this folder.") }
              ForEach(sources) { source in
                Button {
                  guard valid(folder) else {
                    failed = true
                    return
                  }
                  committed = true
                  dismiss()
                  submit(VaultCloudImport(source: source, folder: folder))
                } label: {
                  VStack(alignment: .leading) {
                    Text(verbatim: source.name)
                    Text(
                      verbatim: ByteCountFormatter.string(
                        fromByteCount: source.length, countStyle: .file)
                    )
                    .font(.footnote).foregroundStyle(.secondary)
                  }
                }
              }
            } else {
              ProgressView()
            }
          }
        }
      }
    }

    private func valid(_ choice: ChosenScanDestination) -> Bool {
      !committed && current && choice.scope.scene == scene
        && store.scanDestinationIsCurrent(choice.target, choice: choice)
    }

    private func load() async {
      guard case .intoVault = direction, let choice = folder, valid(choice) else { return }
      let target = choice.target
      let client = store.makeClient(target.session.account)
      let model = model
      let presentation = presentation
      let store = store
      do {
        let credential = try await store.scanDestinationCredential(for: choice, client: client)
        let inventory = try await client.folderSyncInventory(
          space: target.space, folder: target.folder, folderID: target.folderItemID,
          credential: credential
        ) {
          try Task.checkCancellation()
          try await MainActor.run {
            guard store.allowsVaultCloudCopy,
              store.scanDestinationIsCurrent(target, choice: choice),
              model.imageIsCurrent(presentation, ownerScene: choice.scope.scene, in: store)
            else { throw CancellationError() }
          }
        }
        guard !Task.isCancelled, folder?.id == choice.id, valid(choice) else { return }
        sources = try VaultCloudCopy.sources(inventory)
      } catch {
        if !Task.isCancelled && folder?.id == choice.id && current { failed = true }
      }
    }
  }
#endif
