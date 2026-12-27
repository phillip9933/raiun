import RaiunCore
import SwiftUI

/// This check never opens files. The server's checksums are hints for a manual review.
struct BrowserCloudDuplicates: View {
  @EnvironmentObject private var store: AppStore
  let items: [CloudItem]
  let showHidden: Bool
  let includesFile: @Sendable (CloudItem) -> Bool
  let scene: AppLockSceneState.ID?
  let isCurrent: @MainActor @Sendable () -> Bool
  @State private var report: CloudDuplicateReport?
  @Binding var includeSubfolders: Bool
  let close: @MainActor () -> Void
  let open: @MainActor (CloudItem) -> Void
  @State private var resultFolder: URL?
  @State private var request: UUID?
  @State private var failure: LocalizedStringKey?

  var body: some View {
    List {
      Text(
        "Server checksums show possible matches. Review the files before removing any copies."
      )
      .fixedSize(horizontal: false, vertical: true)
      .raiunSettingsRowSurface()
      Toggle("Include subfolders", isOn: $includeSubfolders)
        .disabled(request != nil)
        .accessibilityIdentifier("files.cloud-duplicates.subfolders")
        .raiunSettingsRowSurface()
      Button("Find duplicates", systemImage: "square.on.square") {
        reset()
        request = UUID()
      }
      .disabled(request != nil || !isCurrent())
      .accessibilityIdentifier("files.cloud-duplicates.start")
      .raiunSettingsRowSurface()
      if let report, isCurrent() {
        if report.skipped > 0 {
          Text("Some files could not be checked. Results may be incomplete.")
            .fixedSize(horizontal: false, vertical: true)
            .raiunSettingsRowSurface()
        } else if report.matches.isEmpty {
          Text("No matches found").raiunSettingsRowSurface()
        }
        ForEach(report.matches.indices, id: \.self) { index in
          let match = report.matches[index]
          let group = match.files
          Section {
            ForEach(group.indices, id: \.self) { offset in
              let file = group[offset]
              VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: file.name)
                if let resultFolder {
                  Text(
                    verbatim: FileCheckLocation.label(
                      file, below: resultFolder, named: store.breadcrumbs.last?.name)
                  )
                  .font(.caption).foregroundStyle(.secondary)
                  if FileVersionsContext.sameURL(file.url.deletingLastPathComponent(), resultFolder)
                  {
                    Button("Preview") {
                      guard isCurrent(),
                        let visible = items.first(where: {
                          FileVersionsContext.sameSource($0, file)
                        })
                      else { return }
                      open(visible)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Preview \(file.name)")
                    .frame(minHeight: 44)
                  }
                }
                FileCheckFolderLink(
                  item: file, scene: scene, isCurrent: isCurrent, onLocated: close)
              }
              .fixedSize(horizontal: false, vertical: true)
              .raiunSettingsRowSurface()
            }
          } header: {
            if let size = group.first?.size {
              Text(
                "\(group.count) possible matches · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) · \(match.algorithm)"
              )
            }
          }
        }
      } else if let failure {
        Text(failure).raiunSettingsRowSurface()
      } else if request != nil {
        HStack {
          ProgressView("Checking files…")
          Spacer()
          Button("Cancel") { reset() }.frame(minHeight: 44)
        }
        .raiunSettingsRowSurface()
      }
    }
    .scrollContentBackground(.hidden)
    .accessibilityIdentifier("files.cloud-duplicates.page")
    .privacySensitive()
    .task(id: request) {
      guard let id = request else { return }
      defer { if request == id { request = nil } }
      do {
        let (result, folder) = try await compare(recursive: includeSubfolders)
        guard !Task.isCancelled, request == id, isCurrent() else { return }
        resultFolder = folder
        report = result
      } catch {
        if !Task.isCancelled, request == id, isCurrent() {
          failure =
            (error as? OrdinaryPlacementError) == .treeLimit
            ? "This folder is too large or deep to check safely. Choose a smaller folder."
            : "Could not check these files. Reopen the folder and try again."
        }
      }
    }
    .onChange(of: includeSubfolders) { reset() }
    .onChange(of: showHidden) { reset() }
    .onChange(of: items) { reset() }
    .onDisappear { reset() }
  }

  private func reset() {
    request = nil
    resultFolder = nil
    report = nil
    failure = nil
  }

  private func compare(recursive: Bool) async throws -> (CloudDuplicateReport, URL) {
    guard isCurrent(), !store.isUITest, let scene,
      let revision = store.appLock.ownerSceneRevision(scene),
      let session = store.searchContext(), let space = store.selectedSpace,
      let folder = store.folder, let folderID = store.breadcrumbs.last?.itemID
    else { throw CancellationError() }
    let admission = try store.appLock.captureAdmission()
    let check: @MainActor @Sendable () throws -> Void = { [store, isCurrent] in
      try Task.checkCancellation()
      try store.appLock.require(admission)
      guard isCurrent(), !store.isUITest, store.searchContextIsCurrent(session),
        store.library.isAccountAdmitted(session.account.id),
        store.appLock.ownerSceneRevision(scene) == revision,
        store.selectedSpace.map({ FileVersionsContext.sameSpace($0, space) }) == true,
        store.folder.map({ FileVersionsContext.sameURL($0, folder) }) == true,
        store.breadcrumbs.last?.itemID.utf8.elementsEqual(folderID.utf8) == true
      else { throw CancellationError() }
    }
    try check()
    let files = items.filter { !$0.isFolder && !$0.isEncryptedBoundary }
    let client = store.makeClient(session.account)
    let credential = try await store.credential(session.account)
    try check()
    let showHidden = showHidden
    let includesFile = includesFile
    let result = try await store.network {
      if recursive {
        return try await client.compareCloudFilesInTree(
          folder: folder, folderID: folderID, in: space, credential: credential,
          showHidden: showHidden, includesFile: includesFile, requireCurrent: { try await check() })
      }
      return try await client.compareCloudFiles(
        files, folder: folder, folderID: folderID, in: space, credential: credential,
        requireCurrent: { try await check() })
    }
    try check()
    let current = Dictionary(grouping: store.items, by: { Data($0.id.utf8) })
    for file in result.groups.joined()
    where !recursive || file.url.pathComponents.count == folder.pathComponents.count + 1 {
      guard let entries = current[Data(file.id.utf8)], entries.count == 1,
        recursive
          ? FileVersionsContext.sameSource(entries[0], file)
          : FileVersionsContext.sameCapturedItem(entries[0], file)
      else { throw CancellationError() }
    }
    return (result, folder)
  }
}
