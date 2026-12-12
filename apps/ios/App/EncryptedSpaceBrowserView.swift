#if RAIUN_VAULT_LINKED
  import SwiftUI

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
    @State private var confirmation: Confirmation?
    let presentation: EncryptedSpaceBrowser.Presentation
    let closeScreen: (@MainActor () -> Void)?

    private enum Confirmation {
      case enroll
      case forget
      case removeSavedCopy(UUID)

      var title: LocalizedStringKey {
        switch self {
        case .enroll: "Enable biometric unlock for this vault?"
        case .forget: "Forget biometric unlock for this vault?"
        case .removeSavedCopy: "Remove download?"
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
      presentation.isFolderInventory ? "Encrypted Folders" : "Encrypted Spaces"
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
          ToolbarItem(placement: .cancellationAction) {
            Button("Close") {
              model.revoke(presentation.id)
              if let closeScreen { closeScreen() } else { dismiss() }
            }
            .accessibilityIdentifier("vault.browser.close")
          }
        }
        .confirmationDialog(
          confirmation?.title ?? "Biometric unlock",
          isPresented: Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }),
          titleVisibility: .visible, presenting: confirmation
        ) { confirmation in
          switch confirmation {
          case .enroll:
            Button("Enable biometric unlock") { model.enrollBiometrics(presentation.id, in: store) }
          case .forget:
            Button("Forget biometric unlock", role: .destructive) {
              model.forgetBiometrics(presentation.id, in: store)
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
      .onChange(of: scenePhase) { _, phase in
        if phase != .active { confirmation = nil }
        if phase == .inactive,
          model.keepsBiometricAttemptCovered(presentation.id, owner: sceneID)
        {
          return
        }
        if phase != .active { model.revoke(presentation.id) }
      }
      .onDisappear { model.revoke(presentation.id) }
      .onChange(of: display.options.showHidden) { _, _ in
        model.resetDirectoryPage(presentation.id, in: store)
      }
    }

    @ViewBuilder private var content: some View {
      switch model.state(for: presentation.id, in: store) {
      case .closed:
        Text("Vault closed")
      case .loading:
        ProgressView("Reading vault")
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
        let visible = rows.filter { display.options.includes(name: $0.name) }
        let page = EncryptedSpaceBrowser.directoryPage(
          visible, index: model.directoryPageIndex)
        let offlinePageRevision = model.offlinePageRevision
        List {
          if !nested {
            biometricDirectoryActions
          }
          if nested {
            Button("Parent folder", systemImage: "arrow.up") {
              model.up(presentation.id, in: store)
            }
          }
          offlineStatus
          if visible.isEmpty {
            Text(rows.isEmpty ? "This folder is empty" : "No matching files")
          }
          ForEach(page.rows) { row in
            directoryRow(row)
          }
        }
        .id(page.index)
        .task(id: offlinePageRevision) {
          await model.refreshOfflineAvailability(
            for: page.rows.map(\.id), pageIndex: page.index, pageRevision: offlinePageRevision,
            presentation: presentation.id, ownerScene: sceneID, in: store)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if page.total > EncryptedSpaceBrowser.directoryPageSize {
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
              .disabled(!page.hasPrevious)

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
              .disabled(!page.hasNext)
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
      case .preview(let name, let preview):
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 12) {
            Text(verbatim: name).font(.headline).accessibilityAddTraits(.isHeader)
            switch preview {
            case .some(.plain(let text)):
              Text(verbatim: text)
            case .some(.markdown(let blocks)):
              MarkdownEditorPreview(blocks: blocks)
            case .none:
              Text("This encrypted text file could not be previewed.")
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding()
        }
        .safeAreaInset(edge: .bottom) { backToFolder }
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

        if row.offlineAvailable == true {
          Image(systemName: "arrow.down.circle.fill")
            .foregroundStyle(.secondary)
            .accessibilityLabel("Saved offline")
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
        if row.canPreview {
          if row.offlineAvailable == true {
            Button("Open saved copy", systemImage: "doc") {
              model.preview(
                row.id, presentation: presentation.id, in: store, ownerScene: sceneID,
                savedCopy: true)
            }
          } else {
            Button("Keep offline", systemImage: "arrow.down.circle") {
              model.manageOfflineCopy(
                of: row.id, remove: false, presentation: presentation.id, ownerScene: sceneID,
                in: store)
            }
          }
          Button("Remove download", systemImage: "trash", role: .destructive) {
            confirmation = .removeSavedCopy(row.id)
          }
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
