import RaiunCore
import SwiftUI

@MainActor
struct ExistingCloudNoteCopySheet: View {
  let session: ExistingCloudNoteSession
  let snapshot: CloudNoteCopySnapshot

  @EnvironmentObject private var store: AppStore
  @Environment(\.raiunSceneID) private var sceneID
  @State private var browsingRoot: ExistingNoteCopyDestination?
  @State private var chosenLocation: (folder: ExistingNoteCopyDestination, path: String)?

  var body: some View {
    let chosen = chosenLocation?.folder
    ServerDocumentCopySheet(
      originalName: session.selection.target.item.name, kind: .openCloudNote,
      destination: chosen?.folder ?? store.folderDestination(),
      accessibilityPrefix: "cloud-note-copy", chosenPath: chosenLocation?.path,
      noteFolderPicker: noteFolderPicker,
      isCurrent: { store.existingNoteEditorIsCurrent(session) },
      saveCopy: { name, destination in
        try await store.saveExistingNoteCopy(
          snapshot, basename: name, destination: destination, ownerScene: sceneID,
          session: session, chosen: chosen)
      }
    )
    .task {
      if browsingRoot == nil { browsingRoot = store.noteCopyRoot(session) }
    }
  }

  private var noteFolderPicker: ExistingNoteCopyFolderPicker? {
    guard let browsingRoot else { return nil }
    return ExistingNoteCopyFolderPicker(
      root: browsingRoot, isCurrent: { store.existingNoteEditorIsCurrent(session) },
      loadFolders: { try await store.noteCopyFolders(in: $0, session: session) },
      chooseFolder: { folder, path in chosenLocation = (folder, path) })
  }
}

@MainActor
struct ServerDocumentCopySheet: View {
  let originalName: String
  let kind: NewTextDraftKind
  let destination: OrdinaryFolderDestination?
  let accessibilityPrefix: String
  var chosenPath: String? = nil
  var noteFolderPicker: ExistingNoteCopyFolderPicker? = nil
  let isCurrent: @MainActor () -> Bool
  let saveCopy:
    @MainActor (String, OrdinaryFolderDestination) async throws
      -> ScanBatchUpload.Outcome

  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @State private var choosingFolder = false
  @State private var basename = ""
  @State private var attempted = false
  @State private var work: Task<Void, Never>?
  @State private var message: LocalizedStringKey?
  @FocusState private var nameFocused: Bool

  private var current: Bool {
    scenePhase == .active && isCurrent()
  }

  private var filename: String? {
    try? NewTextDraftStore.copyFilename(basename, kind: kind, differentFrom: originalName)
  }

  var body: some View {
    NavigationStack {
      Form {
        if current, let destination {
          TextDraftOriginSection(
            account: destination.session.account.displayName,
            server: destination.session.account.server,
            space: destination.space.name, folder: chosenPath ?? destination.folderName)
          if noteFolderPicker != nil {
            Section {
              Button("Choose folder", systemImage: "folder") {
                nameFocused = false
                choosingFolder = true
              }
              .disabled(attempted)
              .accessibilityIdentifier("\(accessibilityPrefix).choose-folder")
            }
          }
          Section("Name") {
            TextField("File name", text: $basename)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .focused($nameFocused)
              .submitLabel(.done)
              .onSubmit { nameFocused = false }
              .disabled(attempted)
              .accessibilityIdentifier("\(accessibilityPrefix).name")
            if let filename {
              Text(verbatim: filename)
                .accessibilityIdentifier("\(accessibilityPrefix).filename")
            } else if !basename.isEmpty {
              Text("Enter a different file name.")
                .accessibilityIdentifier("\(accessibilityPrefix).invalid-name")
            }
          }
          Section {
            if let work {
              Button("Stop upload", role: .cancel) { work.cancel() }
            } else if !attempted {
              Button("Save a copy") { save(to: destination) }
                .disabled(filename == nil)
                .accessibilityIdentifier("\(accessibilityPrefix).submit")
            }
            if let message {
              Text(message).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("\(accessibilityPrefix).status")
            }
          }
        }
      }
      .navigationTitle("Save as")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(attempted ? "Close" : "Cancel", role: .cancel) { dismiss() }
            .disabled(work != nil)
        }
      }
    }
    .sheet(isPresented: $choosingFolder) {
      noteFolderPicker
    }
    .privacySensitive()
    .interactiveDismissDisabled(work != nil)
    .onChange(of: current) { _, isCurrent in
      if !isCurrent { closeUnavailableCopy() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background { closeUnavailableCopy() }
    }
    .task {
      if scenePhase == .active && !isCurrent() { closeUnavailableCopy() }
    }
    .onDisappear { work?.cancel() }
  }

  private func closeUnavailableCopy() {
    choosingFolder = false
    work?.cancel()
    dismiss()
  }

  private func save(to destination: OrdinaryFolderDestination) {
    guard current, !choosingFolder, !attempted, filename != nil else { return }
    attempted = true
    nameFocused = false
    let name = basename
    work = Task {
      defer { work = nil }
      do {
        let result = try await saveCopy(name, destination)
        guard current else { return }
        switch result {
        case .uploaded:
          message = "Copy saved to server."
        case .occupied:
          message = "A file with this name already exists in the destination."
        case .notSent:
          message = "Upload stopped before sending. The draft is saved on this device."
        case .unknown:
          message = "Check the destination before trying this upload again."
        }
      } catch {
        guard current else { return }
        if error as? NewTextDraftError == .invalidFilename {
          attempted = false
          message = "Enter a different file name."
        } else {
          message = "The copy could not be prepared."
        }
      }
    }
  }
}

#if DEBUG
  // DEV-LIMIT(IOS-024): Native review with synthetic names and an in-memory callback.
  @MainActor
  struct TextCopyReviewUITestFixture: View {
    static var enabled: Bool {
      let flags = ProcessInfo.processInfo.arguments
      return flags.contains("--ui-testing") && flags.contains("--ui-text-copy-review-test")
    }

    private let destination = OrdinaryFolderDestination(
      session: AccountSearchContext(account: UITestFiles.account, generation: UUID()),
      space: UITestFiles.space, folder: UITestFiles.root, folderName: "Personal",
      folderItemID: UITestFiles.space.rootItemID)
    @State private var presented = false
    @State private var recordedName: String?
    @State private var notePresented = false
    @State private var recordedNote: String?

    var body: some View {
      VStack(spacing: 16) {
        Text("Synthetic Save as review")
        if let recordedName {
          Text(verbatim: recordedName).accessibilityIdentifier("text-copy-fixture.submission")
        }
        Button("Open copy review") { presented = true }
          .accessibilityIdentifier("text-copy-fixture.open")
        Button("Open note copy review") { notePresented = true }
          .accessibilityIdentifier("note-folder-fixture.open")
        if let recordedNote {
          Text(verbatim: recordedNote).accessibilityIdentifier("note-folder-fixture.submission")
        }
      }
      .sheet(isPresented: $notePresented) {
        NoteFolderReviewFixture(originalFolder: destination) { recordedNote = $0 }
      }
      .sheet(isPresented: $presented) {
        ServerDocumentCopySheet(
          originalName: "Original.md", kind: .markdown, destination: destination,
          accessibilityPrefix: "text-file-copy", isCurrent: { true },
          saveCopy: { name, reviewedDestination in
            guard recordedName == nil, reviewedDestination.id == destination.id else {
              throw CancellationError()
            }
            recordedName = try NewTextDraftStore.copyFilename(
              name, kind: .markdown, differentFrom: "Original.md")
            return .notSent
          })
      }
    }
  }

  @MainActor
  private struct NoteFolderReviewFixture: View {
    let originalFolder: OrdinaryFolderDestination
    let submit: @MainActor (String) -> Void
    @State private var selected: ExistingNoteCopyDestination?
    @State private var path: String?

    var body: some View {
      let root = ExistingNoteCopyDestination.reviewFixture(originalFolder)
      let folder = UITestFiles.items[0]
      let child = ExistingNoteCopyDestination.reviewFixture(
        OrdinaryFolderDestination(
          session: originalFolder.session, space: originalFolder.space, folder: folder.url,
          folderName: folder.name, folderItemID: folder.id))
      return ServerDocumentCopySheet(
        originalName: "Original.ocnote", kind: .openCloudNote,
        destination: selected?.folder ?? originalFolder,
        accessibilityPrefix: "cloud-note-copy", chosenPath: path,
        noteFolderPicker: ExistingNoteCopyFolderPicker(
          root: root, isCurrent: { true },
          loadFolders: { parent in
            parent.folder.folderItemID == originalFolder.folderItemID ? [child] : []
          },
          chooseFolder: { folder, path in
            selected = folder
            self.path = path
          }),
        isCurrent: { true },
        saveCopy: { name, destination in
          let filename = try NewTextDraftStore.noteCopyFilename(
            name, differentFrom: "Original.ocnote")
          submit(destination.folderItemID + "/" + filename)
          return .notSent
        })
    }
  }
#endif
