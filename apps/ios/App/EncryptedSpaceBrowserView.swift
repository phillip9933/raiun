#if RAIUN_VAULT_LINKED
  import RaiunCore
  import SwiftUI
  import UniformTypeIdentifiers

  private struct VaultDetailsRoute: Hashable {
    let presentationID: UUID
    let rowID: UUID
  }

  struct EncryptedSpaceBrowserView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.raiunSceneID) private var sceneID
    private var display = BrowserFileDisplayPreferences()
    @ObservedObject var model: EncryptedSpaceBrowser
    @State private var pickingExportFolder = false
    @State private var exportPickerFailed = false
    @State private var memberAccess: SpaceMembersContext?
    @State private var projectEdit: ProjectSpaceEditAccess?
    @State private var closeAfterProjectEdit = false
    private struct CloudExportReview: Identifiable {
      let id: UUID
      let copy: VaultCloudCopy.Export
    }
    @State private var cloudExport: CloudExportReview?
    @State private var selectedExport: UUID?
    @State private var confirmation: Confirmation?
    @State private var folderSharing: VaultFolderSharingSetup?
    @State private var rootRename: VaultRootRenameSetup?
    @State private var rootCreation: VaultRootCreationSetup?
    let presentation: EncryptedSpaceBrowser.Presentation
    let closeScreen: (@MainActor () -> Void)?

    private enum Confirmation {
      case exportFile(UUID)
      case enroll
      case forget
      case disableOffline
      case removeSavedCopy(UUID)
      case saveFileSnapshot(UUID, UUID?, UUID)

      var title: LocalizedStringKey {
        switch self {
        case .exportFile:
          "Save an unencrypted copy to Files? Other apps and people with access to the folder may read it."
        case .enroll: "Enable biometric unlock for this vault?"
        case .forget: "Forget biometric unlock for this vault?"
        case .disableOffline: "Turn off offline unlock?"
        case .removeSavedCopy: "Remove download?"
        case .saveFileSnapshot(_, let expected, _):
          expected == nil
            ? "Save only this file? Choose Allow offline unlock after saving."
            : "Replace the vault snapshot with just this file? You’ll need to enable offline unlock again."
        }
      }
    }

    init(
      model: EncryptedSpaceBrowser, presentation: EncryptedSpaceBrowser.Presentation,
      closeScreen: (@MainActor () -> Void)? = nil
    ) {
      self.closeScreen = closeScreen
      self.model = model
      self.presentation = presentation
    }

    private var title: LocalizedStringKey {
      if presentation.offlineOnly { return "Offline vault snapshot" }
      return presentation.isFolderInventory ? "Encrypted Folders" : "Encrypted Spaces"
    }

    var body: some View {
      NavigationStack {
        Group {
          if scenePhase == .active {
            content
          } else {
            Text("Vault closed")
          }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: VaultDetailsRoute.self) { route in
          VaultRowDetailsDestination(
            model: model, presentationID: route.presentationID, rowID: route.rowID)
        }
        .toolbar {
          if model.rootCreationSetup(presentation.id, ownerScene: sceneID, in: store) != nil {
            ToolbarItem(placement: .primaryAction) {
              Button {
                rootCreation = model.rootCreationSetup(
                  presentation.id, ownerScene: sceneID, in: store)
              } label: {
                Label(
                  presentation.isFolderInventory ? "New encrypted folder" : "New encrypted Space",
                  systemImage: "plus")
              }
              .accessibilityIdentifier("vault.root-create.open")
            }
          }
          if case .directory = model.state(for: presentation.id, in: store),
            model.locationChange == nil, model.copySelection == nil,
            !presentation.offlineOnly, !store.isUITest,
            model.imageIsCurrent(presentation.id, ownerScene: sceneID, in: store)
          {
            ToolbarItem(placement: .primaryAction) {
              Menu {
                Button("Upload file", systemImage: "arrow.up.doc") {
                  model.openVaultTransfers(presentation.id, ownerScene: sceneID, in: store)
                }
                .accessibilityIdentifier("vault.upload.open")
                Button("New folder", systemImage: "folder.badge.plus") {
                  model.startLocationChange(
                    .newFolder, presentation: presentation.id,
                    ownerScene: sceneID, in: store)
                }
                .accessibilityIdentifier("vault.folder.new")
              } label: {
                Label("Add", systemImage: "plus")
              }
              .disabled(model.snapshotProgress != nil)
              .accessibilityIdentifier("vault.add")
            }
          }
          if model.canOpenVaultScan(presentation.id, ownerScene: sceneID, in: store) {
            ToolbarItem(placement: .primaryAction) {
              Button("Scan", systemImage: "doc.viewfinder") {
                model.openVaultScan(presentation.id, ownerScene: sceneID, in: store)
              }
              .accessibilityIdentifier("vault.scan.open")
            }
          }
          ToolbarItem(placement: .cancellationAction) {
            Button("Close") {
              model.revoke(presentation.id)
              if let closeScreen { closeScreen() } else { dismiss() }
            }
            .accessibilityIdentifier("vault.browser.close")
            .disabled(
              model.vaultScan != nil || model.editor(presentation.id, in: store)?.hasEdits == true
                || model.editor(presentation.id, in: store)?.busy == true)
          }
        }
        .sheet(item: $rootCreation) { setup in
          VaultRootCreationView(
            setup: setup,
            create: { proposal, password in
              try await model.createRoot(
                proposal, password: password, presentation: presentation.id,
                ownerScene: sceneID, in: store)
            },
            completed: { model.loadInventory(presentation.id, in: store) })
        }
        .sheet(item: $rootRename) { setup in
          VaultRootRenameView(setup: setup) { review in
            try await model.renameFolderRoot(
              review, presentation: presentation.id, ownerScene: sceneID, in: store)
          }
        }
        .sheet(item: $folderSharing) { setup in
          folderSharingView(setup)
        }
        .confirmationDialog(
          confirmation?.title ?? "Biometric unlock",
          isPresented: Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }),
          titleVisibility: .visible, presenting: confirmation
        ) { confirmation in
          switch confirmation {
          case .exportFile(let id):
            Button("Choose folder") {
              exportPickerFailed = false
              selectedExport = id
              pickingExportFolder = true
            }
          case .enroll:
            Button("Enable biometric unlock") { model.enrollBiometrics(presentation.id, in: store) }
          case .forget:
            Button("Forget biometric unlock", role: .destructive) {
              model.forgetBiometrics(presentation.id, in: store)
            }
          case .disableOffline:
            Button("Turn off offline unlock", role: .destructive) {
              model.disableOfflineUnlock(presentation.id, in: store)
            }
          case .saveFileSnapshot(let id, let expected, let page):
            Button("Save snapshot") {
              model.manageSnapshot(
                remove: false, only: id, expected: expected, page: page,
                presentation: presentation.id, ownerScene: sceneID, in: store)
            }
          case .removeSavedCopy(let id):
            Button("Remove download", role: .destructive) {
              model.manageOfflineCopy(
                of: id, remove: true, presentation: presentation.id, ownerScene: sceneID, in: store)
            }
          }
          Button("Cancel", role: .cancel) {}
        }
        .privacySensitive()
      }
      .interactiveDismissDisabled()
      .sheet(
        item: $projectEdit,
        onDismiss: {
          if closeAfterProjectEdit {
            model.revoke(presentation.id)
            if let closeScreen { closeScreen() } else { dismiss() }
          }
        }
      ) { access in
        ProjectSpaceEditSheet(access: access)
          .onDisappear { closeAfterProjectEdit = access.attemptStarted }
      }
      .sheet(item: $memberAccess) { context in SpaceMembersView(context: context) }
      .onChange(
        of: model.rootCreationSetup(presentation.id, ownerScene: sceneID, in: store) != nil
      ) { _, available in
        if !available { rootCreation = nil }
      }
      .onChange(of: model.imageIsCurrent(presentation.id, ownerScene: sceneID, in: store)) {
        _, current in
        if !current {
          rootRename = nil
          cloudExport = nil
          folderSharing = nil
        }
      }
      .onChange(of: scenePhase) { _, phase in
        if phase != .active {
          projectEdit = nil
          memberAccess = nil
          confirmation = nil
          selectedExport = nil
          cloudExport = nil
        }
        if phase == .inactive,
          model.keepsBiometricAttemptCovered(presentation.id, owner: sceneID)
        {
          return
        }
        if phase != .active { model.revoke(presentation.id, leavingForeground: true) }
      }
      .onDisappear { model.revoke(presentation.id) }
      .onChange(of: display.options.showHidden) { _, _ in
        model.resetDirectoryPage(presentation.id, in: store)
      }
    }

    private func folderSharingView(_ setup: VaultFolderSharingSetup) -> some View {
      VaultFolderSharingView(
        setup: setup,
        list: {
          try await model.withFolderShares(
            setup, presentation: presentation.id, ownerScene: sceneID, in: store
          ) { client, credential, current in
            try await client.list(credential: credential, requireCurrent: current)
          }
        },
        search: { query in
          try await model.withFolderShares(
            setup, presentation: presentation.id, ownerScene: sceneID, in: store
          ) { client, credential, current in
            try await client.search(query: query, credential: credential, requireCurrent: current)
          }
        },
        grant: { recipient, page in
          try await model.withFolderShares(
            setup, presentation: presentation.id, ownerScene: sceneID, in: store
          ) { client, credential, current in
            try await client.grant(
              recipient, from: page, credential: credential, requireCurrent: current)
          }
        },
        revoke: { row in
          try await model.withFolderShares(
            setup, presentation: presentation.id, ownerScene: sceneID, in: store
          ) { client, credential, current in
            try await client.revoke(row, credential: credential, requireCurrent: current)
          }
        })
    }

    @ViewBuilder private var content: some View {
      switch model.state(for: presentation.id, in: store) {
      case .closed:
        Text("Vault closed")
      case .loading:
        VaultFileActivityView(activity: model.fileActivity)
      case .offlinePassword(let enabled, let rejected, let failed):
        offlinePassword(enabled: enabled, rejected: rejected, failed: failed)
      case .noOfflineSnapshot:
        ContentUnavailableView(
          "No snapshot enabled", systemImage: "lock.doc",
          description: Text("Open a vault online, save a snapshot and choose Allow offline unlock.")
        )
      case .offlineFailure:
        ContentUnavailableView(
          "Vault unavailable", systemImage: "lock",
          description: Text("This snapshot could not be opened. Check your saved copy online."))
      case .unavailable:
        VStack(spacing: 16) {
          ContentUnavailableView("Vault unavailable", systemImage: "lock")
          Button("Reload") { model.loadInventory(presentation.id, in: store) }
        }
      case .inventory(let rows):
        if rows.isEmpty {
          let empty: LocalizedStringKey =
            presentation.isFolderInventory ? "No encrypted folders" : "No encrypted Spaces"
          ContentUnavailableView(empty, systemImage: "lock")
        } else {
          List(rows) { row in
            Button {
              model.prepare(row.id, presentation: presentation.id, in: store)
            } label: {
              Label {
                Text(verbatim: row.name)
              } icon: {
                Image(systemName: "lock")
              }
            }
          }
        }
      case .password(let space, let rejected):
        let biometric = model.biometricAction(presentation.id, in: store) == .unlock
        VaultUnlockForm(
          space: space, rejected: rejected,
          password: Binding(
            get: { model.enteredPassword(for: presentation.id, in: store) },
            set: { model.editPassword($0, presentation: presentation.id, in: store) }),
          onUnlock: { model.unlock(presentation.id, in: store) },
          onBack: { model.loadInventory(presentation.id, in: store) },
          backTitle: presentation.isFolderInventory
            ? "Back to encrypted folders" : "Back to Spaces",
          biometricMessage: model.biometricMessage,
          onBiometricUnlock: biometric
            ? { model.unlockWithBiometrics(presentation.id, in: store) } : nil,
          onForgetBiometrics: biometric ? { confirmation = .forget } : nil
        )
      case .directory(let rows, let nested):
        let picking = model.copySelection != nil || model.locationChange != nil
        let browsing = model.copySelection?.review == nil && model.canBrowseLocation
        let visible = rows.filter {
          display.options.includes(name: $0.name) && (!picking || $0.isFolder)
        }
        let page = EncryptedSpaceBrowser.directoryPage(
          visible, index: model.directoryPageIndex)
        let offlinePageRevision = model.offlinePageRevision
        List {
          if let change = model.locationChange {
            VaultLocationControls(model: model, presentation: presentation.id, change: change)
          } else if let selection = model.copySelection {
            copyActions(selection)
          } else {
            copyOutcome
            if exportPickerFailed {
              Text("Couldn’t open the selection in Files. Check access and try again.")
            } else if let result = model.exportResult {
              switch result {
              case .saved: Label("Copy saved in Files.", systemImage: "checkmark.circle")
              case .cloudCopy:
                Label("Copy saved in the cloud folder.", systemImage: "checkmark.circle")
              case .occupied: Text("A file or folder already uses this name.")
              case .failed:
                Text("Couldn’t save the copy. Check the file and choose a writable folder.")
              case .uncertain:
                Text(
                  "Check the destination folder for a complete or partial copy before trying again."
                )
              }
            }
            if let outcome = model.locationResult { VaultLocationNotice(outcome: outcome) }
          }
          if !nested, !picking {
            if let context = model.memberContext(presentation.id, in: store) {
              Menu {
                Button("Space members", systemImage: "person.2") {
                  memberAccess = model.memberContext(presentation.id, in: store)
                }
                .accessibilityIdentifier("vault.members")
                if context.space.id.utf8.elementsEqual(context.space.rootItemID.utf8) {
                  Button("Rename Space", systemImage: "pencil") {
                    projectEdit = store.encryptedProjectEditAccess(
                      for: context, field: .name, in: sceneID)
                  }
                  Button("Edit description", systemImage: "text.alignleft") {
                    projectEdit = store.encryptedProjectEditAccess(
                      for: context, field: .description, in: sceneID)
                  }
                  if context.space.presentation?.totalBytes != nil {
                    Button("Edit storage limit", systemImage: "externaldrive") {
                      projectEdit = store.encryptedProjectEditAccess(
                        for: context, field: .quota, in: sceneID)
                    }
                  }
                }
              } label: {
                Label("Manage encrypted Space", systemImage: "lock.shield")
              }
            }
            if model.folderSharingSetup(presentation.id, ownerScene: sceneID, in: store) != nil {
              Button("Share encrypted folder", systemImage: "person.badge.plus") {
                folderSharing = model.folderSharingSetup(
                  presentation.id, ownerScene: sceneID, in: store)
              }
              .accessibilityIdentifier("vault.folder-share.open")
            }
            if model.folderRootRenameSetup(presentation.id, ownerScene: sceneID, in: store) != nil {
              Button("Rename encrypted folder", systemImage: "pencil") {
                rootRename = model.folderRootRenameSetup(
                  presentation.id, ownerScene: sceneID, in: store)
              }
              .accessibilityIdentifier("vault.root-rename.open")
            }
            biometricDirectoryActions.disabled(model.snapshotProgress != nil)
          }
          if nested, browsing {
            Button("Parent folder", systemImage: "arrow.up") {
              model.up(presentation.id, in: store)
            }
            .disabled(model.snapshotProgress != nil)
          }
          if !picking && !presentation.offlineOnly {
            VaultCameraStatusView(model: model, presentation: presentation.id)
          }
          if nested, !picking {
            Button("Camera backup review", systemImage: "photo.stack") {
              model.openCameraBackupReview(presentation.id, ownerScene: sceneID, in: store)
            }
            .disabled(model.snapshotProgress != nil || model.cameraAutomation.status == .uploading)
            .accessibilityIdentifier("vault.camera-backup.open")
          }
          if !picking {
            VaultSnapshotControls(model: model, presentation: presentation.id, nested: nested)
            offlineStatus
          }
          if visible.isEmpty && !picking {
            Text(rows.isEmpty ? "This folder is empty" : "No matching files")
          }
          if browsing {
            ForEach(page.rows) { row in
              if let change = model.locationChange {
                Button {
                  model.enter(row.id, presentation: presentation.id, in: store)
                } label: {
                  Label {
                    rowLabel(row)
                  } icon: {
                    Image(systemName: "folder")
                  }
                }
                .disabled(!model.canEnterDestination(row.id, selection: change.id))
              } else {
                directoryRow(row).disabled(model.snapshotProgress != nil)
              }
            }
          }
        }
        .id(page.index)
        .sheet(item: $cloudExport) { review in
          VaultCloudCopyView(
            model: model, presentation: presentation.id,
            direction: .outOfVault(review.copy) { request in
              model.exportVaultFile(
                review.id, to: .cloud(request), presentation: presentation.id,
                ownerScene: sceneID, in: store)
            })
        }
        .fileImporter(isPresented: $pickingExportFolder, allowedContentTypes: [.folder]) { result in
          defer { selectedExport = nil }
          guard let id = selectedExport else { return }
          switch result {
          case .success(let url):
            model.exportVaultFile(
              id, to: .files(url), presentation: presentation.id, ownerScene: sceneID, in: store)
          case .failure(let error):
            exportPickerFailed = VaultFileExport.isPickerFailure(error)
          }
        }
        .task(id: offlinePageRevision) {
          await model.refreshOfflineAvailability(
            for: page.rows.map(\.id), pageIndex: page.index, pageRevision: offlinePageRevision,
            presentation: presentation.id, ownerScene: sceneID, in: store)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if browsing,
            page.total > EncryptedSpaceBrowser.directoryPageSize
          {
            HStack(spacing: 8) {
              Button {
                model.showDirectoryPage(
                  page.index - 1, visibleRowCount: page.total, presentation: presentation.id,
                  in: store)
              } label: {
                Image(systemName: "chevron.left")
                  .frame(minWidth: 44, minHeight: 44)
                  .contentShape(Rectangle())
              }
              .accessibilityLabel("Previous page")
              .accessibilityIdentifier("vault.directory.previous-page")
              .disabled(!page.hasPrevious || model.snapshotProgress != nil)

              Spacer(minLength: 4)
              Text("Items \(page.firstItem)–\(page.lastItem) of \(page.total)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(
                  "Items \(page.firstItem) through \(page.lastItem) of \(page.total)")
              Spacer(minLength: 4)

              Button {
                model.showDirectoryPage(
                  page.index + 1, visibleRowCount: page.total, presentation: presentation.id,
                  in: store)
              } label: {
                Image(systemName: "chevron.right")
                  .frame(minWidth: 44, minHeight: 44)
                  .contentShape(Rectangle())
              }
              .accessibilityLabel("Next page")
              .accessibilityIdentifier("vault.directory.next-page")
              .disabled(!page.hasNext || model.snapshotProgress != nil)
            }
            .buttonStyle(.borderless)
            .font(.body)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .background(.bar)
          }
        }
      case .imagePreview(let name, let preview):
        if model.imageIsCurrent(presentation.id, ownerScene: sceneID, in: store) {
          ScrollView {
            VStack(alignment: .leading, spacing: 12) {
              Text(verbatim: name).font(.headline).accessibilityAddTraits(.isHeader)
              if let preview {
                EncryptedImagePreview(image: preview)
                  .id(ObjectIdentifier(preview.bitmap))
              } else {
                Text("This encrypted image could not be previewed.")
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
          }
          .safeAreaInset(edge: .bottom) { backToFolder }
        } else {
          Text("Vault closed")
        }
      case .pdfPreview(let name, let page):
        if model.imageIsCurrent(presentation.id, ownerScene: sceneID, in: store) {
          pdfPreview(name: name, page: page)
        } else {
          Text("Vault closed")
        }
      case .savedSnapshot(let listing):
        snapshotList(listing)
      case .vaultTransfers:
        if let review = model.transferReview {
          VaultTransferView(model: model, presentation: presentation.id, review: review)
        }
      case .cameraBackupReview:
        VaultCameraBackupReviewView(model: model, presentation: presentation.id)
      case .documentScan:
        if let scan = model.vaultScan {
          VaultDocumentScanView(model: model, presentation: presentation.id, scan: scan)
            .id(scan.id)
        }
      case .editing:
        if let edit = model.editor(presentation.id, in: store) {
          VaultTextEditorView(model: model, presentation: presentation.id, id: edit.id)
            .id(edit.id)
        }
      case .preview(let name, let preview):
        VStack(alignment: .leading, spacing: 12) {
          Text(verbatim: name).font(.headline).accessibilityAddTraits(.isHeader)
          switch preview {
          case .some(.plain(let text)):
            ScrollView {
              Text(verbatim: text).frame(maxWidth: .infinity, alignment: .leading)
            }
          case .some(.markdown(let pages)):
            VaultMarkdownPreview(pages: pages, identifier: "vault.reader.preview")
          case .none:
            Text("This encrypted text file could not be previewed.")
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding()
        .safeAreaInset(edge: .bottom) { backToFolder }
      }
    }

    private func offlinePassword(enabled: Date, rejected: Bool, failed: Bool) -> some View {
      Form {
        Section {
          LabeledContent("Offline unlock enabled") {
            Text(enabled, format: .dateTime.year().month().day().hour().minute())
          }
          Text(
            "You can save encrypted drafts offline. Changes to cloud access or the password can’t be checked offline."
          )
          SecureField(
            "Vault password",
            text: Binding(
              get: { model.enteredPassword(for: presentation.id, in: store) },
              set: { model.editPassword($0, presentation: presentation.id, in: store) })
          )
          .autocorrectionDisabled()
          .textInputAutocapitalization(.never)
          .privacySensitive()
          .accessibilityIdentifier("vault.offline.password")
          if rejected { Text("The password or vault proof could not be verified.") }
          Button("Unlock") { model.unlockOffline(presentation.id, in: store) }
            .disabled(model.enteredPassword(for: presentation.id, in: store).isEmpty)
            .accessibilityIdentifier("vault.offline.unlock")
        }
        Section {
          Button("Turn off offline unlock", role: .destructive) { confirmation = .disableOffline }
          if failed { Text("Couldn’t turn off offline unlock.") }
        } footer: {
          Text(
            "The snapshot stays on this device. You’ll need to unlock the vault online to use it.")
        }
      }
    }

    private func snapshotList(_ listing: VaultSnapshotListing) -> some View {
      let visible = listing.rows.filter { row in
        display.options.includes(name: row.name)
          && row.folders.allSatisfy { display.options.includes(name: $0) }
      }
      return List {
        Section("Saved snapshot") {
          if !presentation.offlineOnly {
            Button("Back to folder", systemImage: "arrow.left") {
              model.closeSnapshot(presentation.id, in: store)
            }
          }
          Text(
            "Only the saved versions are shown. Changes in the vault appear after you replace the snapshot."
          )
          .font(.footnote).foregroundStyle(.secondary)
        }
        Section("Files in this snapshot") {
          if visible.isEmpty { Text("No matching files") }
          if visible.contains(where: {
            !$0.entry.supportsDraft && EncryptedSpaceBrowser.TextPreview.supports(name: $0.name)
          }) {
            Text("Save this snapshot again while online to edit these files offline.")
              .font(.footnote).foregroundStyle(.secondary)
          }
          ForEach(visible) { row in
            HStack {
              Button {
                model.previewSnapshot(
                  row.id, presentation: presentation.id, ownerScene: sceneID, in: store)
              } label: {
                VStack(alignment: .leading, spacing: 4) {
                  Text(verbatim: row.name)
                  if !row.folders.isEmpty {
                    Text(verbatim: row.folders.joined(separator: " / ")).font(.caption)
                      .foregroundStyle(.secondary)
                  }
                }
              }
              .accessibilityIdentifier("vault.snapshot.file")
              Spacer()
              if row.entry.supportsDraft,
                EncryptedSpaceBrowser.TextPreview.supports(name: row.name)
              {
                Button("Edit saved text", systemImage: "pencil") {
                  model.editSavedText(
                    row.id, presentation: presentation.id, ownerScene: sceneID, in: store)
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityValue(Text(verbatim: row.name))
                .accessibilityIdentifier("vault.snapshot.edit")
              }
            }
            .buttonStyle(.borderless)
          }
        }
      }
    }

    private func rowLabel(_ row: EncryptedSpaceBrowser.Row) -> some View {
      VStack(alignment: .leading) {
        Text(verbatim: display.options.name(row.name, isFolder: row.isFolder))
        if display.showSize, let bytes = row.estimatedBytes {
          Text(
            "Estimated size: \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }
    }

    @ViewBuilder private var offlineStatus: some View {
      if let status = model.offlineStatus {
        let title: LocalizedStringKey =
          switch status {
          case .saving: "Saving vault file offline…"
          case .saved: "Saved offline"
          case .missing: "No current saved vault copy."
          case .removed: "Saved vault copy removed."
          case .unavailable: "Couldn’t access the saved vault copy."
          }
        if status == .saving {
          ProgressView(title).accessibilityIdentifier("vault.offline.status")
        } else {
          Text(title).font(.footnote).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("vault.offline.status")
          if status == .saved {
            Text("Open saved files after verifying and unlocking the vault online.")
              .font(.footnote).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
    }

    @ViewBuilder private func copyActions(_ selection: EncryptedSpaceBrowser.CopySelection)
      -> some View
    {
      Section {
        Label {
          Text(verbatim: selection.name)
        } icon: {
          Image(systemName: "doc.on.doc")
        }
        LabeledContent("Destination") { Text(verbatim: model.copyPath) }
        if let review = selection.review {
          LabeledContent("New name") { Text(verbatim: review.target.name) }
          Text(
            "This creates a separate copy. A concurrent upload with the same unique name could still be overwritten."
          )
          .font(.footnote)
          Button("Confirm copy") {
            model.applyCopy(review.id, presentation: presentation.id, in: store)
          }
          .accessibilityIdentifier("vault.copy.confirm")
        } else {
          Button("Copy here") {
            model.reviewCopy(selection.id, presentation: presentation.id, in: store)
          }
          .accessibilityIdentifier("vault.copy.here")
        }
        Button("Cancel", role: .cancel) {
          model.cancelCopy(selection.id, presentation: presentation.id, in: store)
        }
      } header: {
        Text("Copy within vault")
      }
    }

    @ViewBuilder private var copyOutcome: some View {
      if let result = model.copyResult {
        switch result {
        case .saved: Label("Encrypted copy saved.", systemImage: "checkmark.circle")
        case .failed: Text("Couldn’t copy this file. Check the source and destination.")
        case .unconfirmed:
          Text("Couldn’t verify the copy. Check the destination before trying again.")
        }
      }
    }

    private func directoryRow(_ row: EncryptedSpaceBrowser.Row) -> some View {
      HStack(spacing: 8) {
        Group {
          if row.isFolder {
            Button {
              model.enter(row.id, presentation: presentation.id, in: store)
            } label: {
              Label {
                rowLabel(row)
              } icon: {
                Image(systemName: "folder")
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .contentShape(Rectangle())
            }
          } else if row.canPreview {
            Button {
              model.preview(row.id, presentation: presentation.id, in: store, ownerScene: sceneID)
            } label: {
              Label {
                rowLabel(row)
              } icon: {
                Image(systemName: "doc.text")
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .contentShape(Rectangle())
            }
          } else {
            Label {
              rowLabel(row)
            } icon: {
              Image(systemName: "doc")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        .buttonStyle(.plain)

        if row.hasSavedCopy {
          Image(systemName: "arrow.down.circle.fill")
            .foregroundStyle(.secondary)
            .accessibilityLabel(
              row.inSnapshot ? LocalizedStringKey("In vault snapshot") : "Saved offline"
            )
            .accessibilityIdentifier("vault.entry.offline-status")
        }

        NavigationLink(value: VaultDetailsRoute(presentationID: presentation.id, rowID: row.id)) {
          Image(systemName: "info.circle")
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        #if compiler(>=6.2)
          .navigationLinkIndicatorVisibility(.hidden)
        #endif
        .accessibilityLabel("Details")
        .accessibilityIdentifier("vault.entry.details")
      }
      .contextMenu {
        if row.canExport && model.copySelection == nil {
          Button("Save to Files", systemImage: "square.and.arrow.down") {
            confirmation = .exportFile(row.id)
          }
          .accessibilityIdentifier("vault.entry.export")
          if store.allowsVaultCloudCopy, let size = row.estimatedBytes,
            let copy = try? VaultCloudCopy.Export(original: row.name, length: size)
          {
            Button("Copy to cloud folder", systemImage: "icloud.and.arrow.up") {
              exportPickerFailed = false
              cloudExport = CloudExportReview(id: row.id, copy: copy)
            }
          }
        }
        if row.canRelocate && !row.draftAvailable && !row.onlineTextDraftAvailable
          && model.copySelection == nil
        {
          Button("Move within vault", systemImage: "folder") {
            model.startLocationChange(
              .move, row: row.id, presentation: presentation.id,
              ownerScene: sceneID, in: store)
          }
          .accessibilityIdentifier("vault.entry.move")
          Button("Rename", systemImage: "pencil") {
            model.startLocationChange(
              .rename, row: row.id, presentation: presentation.id,
              ownerScene: sceneID, in: store)
          }
          .accessibilityIdentifier("vault.entry.rename")
        }
        if row.canCopy && model.copySelection == nil {
          Button("Copy within vault", systemImage: "doc.on.doc") {
            model.selectCopy(row.id, presentation: presentation.id, ownerScene: sceneID, in: store)
          }
          .accessibilityIdentifier("vault.entry.copy")
        }
        if model.canEditOnlineText(row, in: store) {
          Button(
            row.onlineTextDraftAvailable
              ? LocalizedStringKey("Open encrypted online draft") : "Edit text online",
            systemImage: "pencil"
          ) {
            model.editOnlineText(
              row.id, presentation: presentation.id, ownerScene: sceneID, in: store)
          }
          .accessibilityIdentifier("vault.entry.edit-online")
        }
        if row.canPreview {
          if EncryptedSpaceBrowser.TextPreview.supports(name: row.name),
            row.hasSavedCopy || row.draftAvailable
          {
            Button(
              row.draftAvailable ? LocalizedStringKey("Edit encrypted draft") : "Edit saved text",
              systemImage: "pencil"
            ) {
              model.editSavedText(
                row.id, presentation: presentation.id, ownerScene: sceneID, in: store)
            }
            .accessibilityIdentifier("vault.entry.edit")
          }
          if !row.hasSavedCopy {
            Button("Keep offline", systemImage: "arrow.down.circle") {
              model.manageOfflineCopy(
                of: row.id, remove: false, presentation: presentation.id, ownerScene: sceneID,
                in: store)
            }
          }
          if row.individualDownload {
            Button("Remove download", systemImage: "trash", role: .destructive) {
              confirmation = .removeSavedCopy(row.id)
            }
          }
        }
        if row.hasSavedCopy {
          Button("Open saved copy", systemImage: "doc") {
            model.preview(
              row.id, presentation: presentation.id, in: store, ownerScene: sceneID,
              savedCopy: true)
          }
        }
        if model.snapshotReady, row.canSnapshot, !row.inSnapshot {
          let editing = EncryptedSpaceBrowser.TextPreview.supports(name: row.name)
          Button(
            editing ? LocalizedStringKey("Snapshot for offline editing") : "Save snapshot",
            systemImage: "doc.badge.clock"
          ) {
            confirmation = .saveFileSnapshot(
              row.id, model.snapshot?.generation, model.offlinePageRevision)
          }
          .accessibilityIdentifier(editing ? "vault.entry.edit-offline" : "vault.entry.snapshot")
        }
        if model.canTrash(row) {
          Button("Move to Raiun Trash", systemImage: "trash", role: .destructive) {
            model.startLocationChange(
              .trash, row: row.id, presentation: presentation.id,
              ownerScene: sceneID, in: store)
          }
          .accessibilityIdentifier("vault.entry.trash")
        }
      }
    }

    private func pdfPreview(name: String, page: VaultPDFPage?) -> some View {
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          Text(verbatim: name).font(.headline).accessibilityAddTraits(.isHeader)
          if let page {
            EncryptedImagePreview(
              image: VaultStillImage(bitmap: page.bitmap), label: "Encrypted PDF page",
              viewportHeight: 350
            )
            .id(page.pageNumber)
          } else {
            Text("This encrypted PDF could not be previewed.")
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        VStack(spacing: 0) {
          if let page { pdfPager(page) }
          backToFolder
        }
      }
    }

    private func pdfPager(_ page: VaultPDFPage) -> some View {
      HStack {
        Button {
          model.showPDFPage(
            page.pageNumber - 1, presentation: presentation.id, ownerScene: sceneID, in: store)
        } label: {
          Image(systemName: "chevron.left").frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Previous page")
        .accessibilityIdentifier("vault.pdf.previous-page")
        .disabled(page.pageNumber == 1 || model.pdfPageIsChanging)
        Spacer(minLength: 4)
        Text("Page \(page.pageNumber) of \(page.pageCount)")
          .font(.subheadline.monospacedDigit())
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("vault.pdf.page-count")
        Spacer(minLength: 4)
        Button {
          model.showPDFPage(
            page.pageNumber + 1, presentation: presentation.id, ownerScene: sceneID, in: store)
        } label: {
          Image(systemName: "chevron.right").frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Next page")
        .accessibilityIdentifier("vault.pdf.next-page")
        .disabled(page.pageNumber == page.pageCount || model.pdfPageIsChanging)
      }
      .buttonStyle(.borderless)
      .padding(.horizontal, 12)
      .background(.bar)
    }

    private var backToFolder: some View {
      Button("Back to folder") { model.closePreview(presentation.id, in: store) }
        .padding()
        .frame(maxWidth: .infinity)
        .background(.bar)
    }
  }

  private struct VaultRowDetailsDestination: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.raiunSceneID) private var sceneID
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: EncryptedSpaceBrowser
    let presentationID: UUID
    let rowID: UUID
    private var display = BrowserFileDisplayPreferences()

    init(model: EncryptedSpaceBrowser, presentationID: UUID, rowID: UUID) {
      self.model = model
      self.presentationID = presentationID
      self.rowID = rowID
    }

    var body: some View {
      Group {
        if scenePhase == .active,
          let row = model.rowForDetails(
            rowID, presentation: presentationID, ownerScene: sceneID, in: store)
        {
          details(row)
        } else {
          Text("Vault closed")
        }
      }
      .navigationTitle("Details")
      .navigationBarTitleDisplayMode(.inline)
      .privacySensitive()
    }

    private func details(_ row: EncryptedSpaceBrowser.Row) -> some View {
      List {
        Section("Name") {
          Text(verbatim: row.name)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("vault.details.name")
        }
        Section("File type") {
          Text(row.isFolder ? "Folder" : "File")
            .accessibilityIdentifier("vault.details.type")
        }
        if display.showSize {
          Section("Size") {
            if let bytes = row.estimatedBytes {
              Text(
                "Estimated size: \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
              )
              .monospacedDigit()
              .accessibilityIdentifier("vault.details.size")
            } else {
              Text("Size unavailable")
                .accessibilityIdentifier("vault.details.size")
            }
          }
        }
      }
    }
  }

  extension EncryptedSpaceBrowserView {
    @ViewBuilder fileprivate var biometricDirectoryActions: some View {
      let action = model.biometricAction(presentation.id, in: store)
      if action == .enroll {
        Button("Enable biometric unlock", systemImage: "touchid") {
          confirmation = .enroll
        }
        .accessibilityIdentifier("vault.biometric.enroll")
      }
      if action == .forget {
        Button("Forget biometric unlock", systemImage: "nosign") {
          confirmation = .forget
        }
        .accessibilityIdentifier("vault.biometric.forget")
      }
      if let message = model.biometricMessage {
        Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  struct VaultUnlockForm: View {
    @Environment(\.raiunTheme) private var theme
    let space: String
    let rejected: Bool
    @Binding var password: String
    let onUnlock: () -> Void
    let onBack: () -> Void
    var backTitle: LocalizedStringKey = "Back to Spaces"
    var biometricMessage: String? = nil
    var onBiometricUnlock: (() -> Void)? = nil
    var onForgetBiometrics: (() -> Void)? = nil

    var body: some View {
      Form {
        Section {
          Text("Unlock \(space)")
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
          SecureField(
            "Vault password", text: $password,
            prompt: Text("Vault password").foregroundStyle(theme.mutedText)
          )
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .privacySensitive()
          if rejected { Text("The password or vault proof could not be verified.") }
          Button("Unlock", action: onUnlock).disabled(password.isEmpty)
          if let onBiometricUnlock {
            Button("Unlock with biometrics", systemImage: "touchid", action: onBiometricUnlock)
              .accessibilityIdentifier("vault.biometric.unlock")
          }
          if let biometricMessage {
            Text(verbatim: biometricMessage).fixedSize(horizontal: false, vertical: true)
          }
        }
        Button(backTitle, action: onBack)
        if let onForgetBiometrics {
          Button("Forget biometric unlock", role: .destructive, action: onForgetBiometrics)
            .accessibilityIdentifier("vault.biometric.forget")
        }
      }
    }
  }
#endif
