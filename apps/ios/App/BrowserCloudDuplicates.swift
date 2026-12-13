import RaiunCore
import SwiftUI

/// This check never opens files. The server's checksums are hints for a manual review.
struct BrowserCloudDuplicates: View {
  @EnvironmentObject private var store: AppStore
  let items: [CloudItem]
  let scene: AppLockSceneState.ID?
  let isCurrent: @MainActor @Sendable () -> Bool
  let close: @MainActor () -> Void
  @State private var report: CloudDuplicateReport?
  @State private var failed = false

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("Find cloud duplicates").font(.headline).accessibilityAddTraits(.isHeader)
        Spacer()
        Button(action: close) {
          if report == nil && !failed { Text("Cancel") } else { Text("Done") }
        }
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityIdentifier("files.cloud-duplicates.done")
      }
      .padding(.horizontal)
      List {
        Text(
          "Raiun compares server checksums for files shown in this folder. Review matches before removing any copies."
        )
        .fixedSize(horizontal: false, vertical: true)
        .raiunSettingsRowSurface()
        if let report, isCurrent() {
          if report.skipped > 0 {
            Text("Some files could not be checked. Results may be incomplete.")
              .fixedSize(horizontal: false, vertical: true)
              .raiunSettingsRowSurface()
          }
          if report.matches.isEmpty {
            Text("No matches found").raiunSettingsRowSurface()
          }
          ForEach(report.matches.indices, id: \.self) { index in
            let match = report.matches[index]
            let group = match.files
            Section {
              ForEach(group.indices, id: \.self) { offset in
                let file = group[offset]
                Text(verbatim: file.name)
                  .fixedSize(horizontal: false, vertical: true)
                  .raiunSettingsRowSurface()
              }
            } header: {
              if let size = group.first?.size {
                Text(
                  verbatim:
                    "\(group.count) × \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) · \(match.algorithm)"
                )
              }
            }
          }
        } else if failed {
          Text("Could not check these files. Reopen the folder and try again.")
            .raiunSettingsRowSurface()
        } else {
          ProgressView("Checking files…").raiunSettingsRowSurface()
        }
      }
      .scrollContentBackground(.hidden)
      .accessibilityIdentifier("files.cloud-duplicates.page")
    }
    .background { RaiunMenuBackground() }
    .privacySensitive()
    .task {
      do {
        let result = try await compare()
        guard !Task.isCancelled, isCurrent() else { return }
        report = result
      } catch {
        if !Task.isCancelled, isCurrent() { failed = true }
      }
    }
    .onDisappear { report = nil }
  }

  private func compare() async throws -> CloudDuplicateReport {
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
    let result = try await store.network {
      try await client.compareCloudFiles(
        files, folder: folder, folderID: folderID, in: space, credential: credential,
        requireCurrent: { try await check() })
    }
    try check()
    let current = Dictionary(grouping: store.items, by: { Data($0.id.utf8) })
    for file in result.groups.joined() {
      guard let entries = current[Data(file.id.utf8)], entries.count == 1,
        FileVersionsContext.sameCapturedItem(entries[0], file)
      else { throw CancellationError() }
    }
    return result
  }
}
