import SwiftUI

struct OrdinaryCopyBatchView: View {
  let scope: OrdinaryCopyBatchScope

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var trail: [OrdinaryCopyBatchFolder] = []
  @State private var folders: [OrdinaryCopyBatchFolder] = []
  @State private var levelReady = false
  @State private var reloadID = UUID()
  @State private var review: OrdinaryCopyBatchReview?
  @State private var result: OrdinaryCopyBatchResult?
  @State private var operation: Task<Void, Never>?
  @State private var copying = false
  @State private var failure = false

  private var current: Bool {
    scenePhase == .active && sceneID == scope.scene && store.ordinaryCopyBatchUIIsCurrent(scope)
  }

  var body: some View {
    NavigationStack {
      Form {
        if current {
          if let result {
            receipt(result)
          } else if let review {
            confirmation(review)
          } else {
            destination
          }
          if failure { Text("The copy could not start. Check the destination.") }
        }
      }
      .navigationTitle("Copy selected files")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          if copying {
            Button("Stop", role: .cancel) { operation?.cancel() }
          } else {
            let title: LocalizedStringKey = result == nil ? "Cancel" : "Close"
            Button(title, role: .cancel) { dismiss() }
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          if current, let review, result == nil, !copying {
            Button("Copy") { submit(review) }
              .accessibilityIdentifier("files.copy-batch.confirm")
          }
        }
      }
    }
    .task(id: reloadID) { await loadFolders() }
    .interactiveDismissDisabled(copying)
    .privacySensitive()
    .onChange(of: current, initial: true) { _, active in
      if !active { dismiss() }
    }
    .onDisappear { operation?.cancel() }
  }

  private var destination: some View {
    let heading: LocalizedStringKey = trail.isEmpty ? "Spaces" : "Browse folders"
    return Group {
      Section("Destination") {
        if let folder = trail.last {
          Text(verbatim: trail.map(\.name).joined(separator: " / "))
          Button("Up one folder", systemImage: "arrow.up") {
            guard current, operation == nil else { return }
            trail.removeLast()
            reload()
          }
          Button("Use this folder") { prepareReview(folder) }
            .disabled(!levelReady || operation != nil)
            .accessibilityIdentifier("files.copy-batch.choose")
        }
      }
      Section(heading) {
        if levelReady {
          ForEach(folders) { folder in
            Button(folder.name, systemImage: "folder") {
              guard current, operation == nil else { return }
              trail.append(folder)
              reload()
            }
          }
          if folders.isEmpty {
            if trail.isEmpty {
              Text("No Spaces available")
            } else {
              Text("No ordinary child folders. You can use this folder.")
            }
          }
        } else if failure {
          Button("Retry", action: reload)
        } else {
          ProgressView("Loading folders…")
        }
      }
    }
  }

  private func confirmation(_ selectedReview: OrdinaryCopyBatchReview) -> some View {
    Group {
      Section("Destination") {
        Text(verbatim: trail.map(\.name).joined(separator: " / "))
        Text(verbatim: scope.context.account.displayName)
      }
      Section("Files") {
        ForEach(selectedReview.names.indices, id: \.self) { index in
          Text(verbatim: selectedReview.names[index])
        }
      }
      Section {
        if copying {
          ProgressView("Copying selected files…")
        } else {
          Button("Change destination") {
            review = nil
            reload()
          }
        }
      }
    }
  }

  private func receipt(_ result: OrdinaryCopyBatchResult) -> some View {
    Section {
      Text("Copied \(result.acknowledged) of \(result.requested) files")
      if result.uncertain > 0 {
        Text("A copy could not be confirmed. Check the destination before trying again.")
      } else if result.rejected > 0 {
        Text("The copy stopped when a file could not be copied.")
      }
      if result.unattempted > 0 {
        Text("\(result.unattempted) files were left unattempted.")
      }
      if result.refreshFailed { Text("Refresh the file list to check the latest changes.") }
    }
    .accessibilityIdentifier("files.copy-batch.result")
  }

  private func reload() {
    folders = []
    levelReady = false
    failure = false
    reloadID = UUID()
  }

  private func loadFolders() async {
    guard current else { return }
    let expected = reloadID
    do {
      let loaded: [OrdinaryCopyBatchFolder]
      if let folder = trail.last {
        loaded = try await store.ordinaryCopyBatchFolders(in: folder, scope: scope)
      } else {
        loaded = try store.ordinaryCopyBatchRoots(scope)
      }
      guard !Task.isCancelled, current, expected == reloadID else { return }
      folders = loaded
      levelReady = true
    } catch {
      if !Task.isCancelled, current, expected == reloadID { failure = true }
    }
  }

  private func prepareReview(_ folder: OrdinaryCopyBatchFolder) {
    guard current, operation == nil, levelReady, folder.id == trail.last?.id else { return }
    failure = false
    operation = Task { @MainActor in
      defer { operation = nil }
      do {
        let selected = try await store.reviewOrdinaryCopyBatch(scope, to: folder)
        guard !Task.isCancelled, current, folder.id == trail.last?.id else { return }
        review = selected
      } catch {
        if !Task.isCancelled, current { failure = true }
      }
    }
  }

  private func submit(_ selectedReview: OrdinaryCopyBatchReview) {
    guard current, operation == nil, review === selectedReview, result == nil else { return }
    copying = true
    failure = false
    operation = Task { @MainActor in
      defer {
        copying = false
        operation = nil
      }
      do {
        let receipt = try await store.runOrdinaryCopyBatch(selectedReview)
        if current { result = receipt }
      } catch {
        if current { failure = true }
      }
    }
  }
}
