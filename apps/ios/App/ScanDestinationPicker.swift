import RaiunCore
import SwiftUI

struct ScanDestinationPicker: View {
  let scope: ScanDestinationScope
  let onChoose: (ChosenScanDestination) -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var trail: [ScanFolderCandidate] = []
  @State private var rows: [ScanFolderCandidate] = []
  @State private var loadedLevel: UUID?
  @State private var loading = true
  @State private var failed = false
  @State private var confirming: Task<Void, Never>?

  private var location: ScanFolderCandidate? { trail.last }
  private var current: Bool {
    phase == .active && sceneID == scope.scene && store.scanDestinationScopeIsCurrent(scope)
  }

  var body: some View {
    NavigationStack {
      List {
        if current {
          accountSection
          folderSection
        } else {
          Text("Scan destination is unavailable.")
        }
      }
      .navigationTitle("Choose scan destination")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
      }
      .safeAreaInset(edge: .bottom) {
        Button("Scan in this folder", action: confirm)
          .buttonStyle(.borderedProminent)
          .controlSize(.large)
          .disabled(!current || location == nil || loading || failed || confirming != nil)
          .accessibilityIdentifier("scan.destination.confirm")
          .frame(maxWidth: .infinity)
          .padding()
          .background(.bar)
      }
    }
    .privacySensitive()
    .task(id: location?.id) { await load(location) }
    .onChange(of: current) { _, value in if !value { dismiss() } }
    .onDisappear { confirming?.cancel() }
  }

  private var accountSection: some View {
    Section("Account") {
      Text(verbatim: scope.origin.session.account.displayName)
    }
  }

  private var folderSection: some View {
    Section(location == nil ? "Spaces" : "Folders") {
      if let location {
        Text(verbatim: location.name).font(.headline)
        Button("Up one folder", systemImage: "arrow.up") {
          trail.removeLast()
          failed = false
        }
        .disabled(confirming != nil)
      }
      if loading || loadedLevel != location?.id {
        ProgressView("Checking folders…")
      } else if rows.isEmpty && !failed {
        Text(location == nil ? "No ordinary Spaces are available." : "No folders are available.")
      } else {
        ForEach(rows) { row in
          Button {
            trail.append(row)
            failed = false
          } label: {
            Label {
              Text(verbatim: row.name)
            } icon: {
              Image(systemName: "folder")
            }
          }
          .disabled(confirming != nil)
        }
      }
      if failed { Text("This destination could not be verified. Choose a different folder.") }
    }
  }

  private func load(_ folder: ScanFolderCandidate?) async {
    guard current else { return }
    loading = true
    rows = []
    failed = false
    do {
      let result: [ScanFolderCandidate]
      if let folder {
        result = try await store.scanDestinationFolders(in: folder, scope: scope)
      } else {
        result = try store.scanDestinationRoots(scope)
      }
      guard !Task.isCancelled, current, location?.id == folder?.id else { return }
      rows = result
    } catch {
      guard !Task.isCancelled, current, location?.id == folder?.id else { return }
      failed = true
    }
    loadedLevel = folder?.id
    loading = false
  }

  private func confirm() {
    guard current, let folder = location, confirming == nil else { return }
    confirming = Task { @MainActor in
      defer { confirming = nil }
      do {
        let choice = try await store.chooseScanDestination(folder, scope: scope)
        guard !Task.isCancelled, current, location?.id == folder.id else { return }
        onChoose(choice)
        dismiss()
      } catch {
        if !Task.isCancelled, current { failed = true }
      }
    }
  }
}
