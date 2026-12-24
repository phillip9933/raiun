import RaiunCore
import SwiftUI

/// Sheet-local state disappears on cancellation or a new comparison.
struct FolderSyncSelectionView: View {
  typealias Choice = FolderSyncPreview.NewFileChoice
  let pair: FolderSyncPair
  let path: FolderSyncPath
  let batch: FolderSyncPreview.NewFileBatch
  let ready: Bool
  let cancel: () -> Void
  let copy: (Set<Choice.ID>) -> Void
  @Environment(\.raiunTheme) private var theme
  var body: some View {
    SyncSelectionPicker(
      pair: pair, path: path, choices: batch.choices, ready: ready,
      title: "Select changes", action: "Apply changes",
      hint: batch.canSelectAll
        ? nil
        : "Choose up to 8 changes totaling 128 MiB or less. Replacements count the larger file size. Compare again to continue.",
      permits: batch.permits, additions: batch.availableAdditions,
      row: label, warning: warning, cancel: cancel,
      apply: { copy(Set($0.map(\.id))) })
  }

  private func label(_ choice: Choice) -> some View {
    let parents = choice.path.steps.dropFirst(path.steps.count).map(\.name)
    return VStack(alignment: .leading, spacing: 5) {
      relativePath(parents, choice.row.name)
      switch choice.row.value {
      case .suggestUpload(_, nil):
        Label("Upload to cloud", systemImage: "arrow.up.to.line")
          .font(.subheadline)
      case .suggestDownload(_, nil):
        Label("Download to device", systemImage: "arrow.down.to.line")
          .font(.subheadline)
      case .offerLocalEdit(let local, let previous):
        Label("Replace cloud file", systemImage: "exclamationmark.triangle")
          .font(.subheadline.bold())
        if let original = previous.remote.size, let replacement = local.size {
          Text(verbatim: size(original) + " → " + size(replacement))
            .font(.footnote).foregroundStyle(theme.mutedText)
        }
      case .offerServerCopy(let copy):
        Label("Save a separate device copy", systemImage: "doc.on.doc")
          .font(.subheadline)
        relativePath(parents, copy.destinationName).font(.subheadline)
      default:
        Text("Review both copies. Neither will be replaced.").font(.footnote)
      }
      if !isReplacement(choice) {
        Text(verbatim: size(choice.bytes))
          .font(.footnote).foregroundStyle(theme.mutedText)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private func relativePath(_ parents: [String], _ name: String) -> Text {
    Text(verbatim: (parents + [name]).joined(separator: " / "))
  }

  private func size(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
  }

  private func isReplacement(_ choice: Choice) -> Bool {
    if case .offerLocalEdit = choice.row.value { return true }
    return false
  }

  private func isCreate(_ choice: Choice) -> Bool {
    if case .suggestUpload(_, nil) = choice.row.value { return true }
    return false
  }

  @ViewBuilder private func warning(_ choices: [Choice]) -> some View {
    if choices.contains(where: isReplacement) {
      Text(
        "The selected device edits will replace the listed cloud files. Raiun checks each cloud version before uploading."
      )
    }
    if choices.contains(where: isCreate) {
      Text("Avoid simultaneous changes. Some servers may replace a file created at the same time.")
    }
  }
}

struct FolderSyncFolderSelectionView: View {
  typealias Proposal = FolderSyncPreview.FolderProposal
  let pair: FolderSyncPair
  let path: FolderSyncPath
  let proposals: [Proposal]
  let ready: Bool
  let cancel: () -> Void
  let create: ([Proposal]) -> Void

  var body: some View {
    let ids = Set(proposals.map(\.id))
    return SyncSelectionPicker(
      pair: pair, path: path, choices: proposals, ready: ready,
      title: "Select folders", action: "Create empty folders",
      hint: "Choose up to 8 empty folders. Compare again to review their contents.",
      permits: { (1...8).contains($0.count) && $0.isSubset(of: ids) },
      additions: { $0.count < 8 ? ids.subtracting($0) : [] },
      row: label,
      warning: { _ in
        Text(
          "You can create an empty folder on the missing side. Compare again to review its contents."
        )
      }, cancel: cancel, apply: create)
  }

  private func label(_ proposal: Proposal) -> some View {
    let destination: LocalizedStringKey = proposal.onDevice ? "Device folder" : "Cloud folder"
    let root = proposal.onDevice ? pair.name : pair.space.destinationLabel(for: pair.folder)
    return VStack(alignment: .leading, spacing: 5) {
      Label(destination, systemImage: proposal.onDevice ? "iphone" : "cloud").font(.caption)
      Text(verbatim: path.label(relativeTo: root) + " / " + proposal.name)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

private struct SyncSelectionPicker<Choice: Identifiable, Row: View, Warning: View>: View {
  let pair: FolderSyncPair
  let path: FolderSyncPath
  let choices: [Choice]
  let ready: Bool
  let title: LocalizedStringKey
  let action: LocalizedStringKey
  let hint: LocalizedStringKey?
  let permits: (Set<Choice.ID>) -> Bool
  let additions: (Set<Choice.ID>) -> Set<Choice.ID>
  let row: (Choice) -> Row
  let warning: ([Choice]) -> Warning
  let cancel: () -> Void
  let apply: ([Choice]) -> Void
  @Environment(\.raiunTheme) private var theme
  @State private var selected: Set<Choice.ID> = []
  @State private var confirming = false

  var body: some View {
    let available = additions(selected)
    let clear = selected.count == choices.count || !permits(Set(choices.map(\.id)))
    let selectLabel: LocalizedStringKey = clear ? "Clear selection" : "Select all"
    return NavigationStack {
      List {
        FolderSyncLabels(pair: pair, path: path).raiunSettingsRowSurface()
        if let hint {
          Text(hint).font(.footnote).foregroundStyle(theme.mutedText)
            .raiunSettingsRowSurface()
        }
        ForEach(choices) { choice in
          Toggle(
            isOn: Binding(
              get: { selected.contains(choice.id) },
              set: { checked in
                guard !confirming else { return }
                if checked {
                  guard additions(selected).contains(choice.id) else { return }
                  selected.insert(choice.id)
                } else {
                  selected.remove(choice.id)
                }
              })
          ) {
            row(choice)
          }
          .disabled(!selected.contains(choice.id) && !available.contains(choice.id))
          .accessibilityIdentifier("sync.selectNew")
          .raiunSettingsRowSurface()
        }
      }
      .safeAreaInset(edge: .bottom) {
        HStack {
          Text("\(selected.count) selected")
          Spacer()
          Button(selectLabel) {
            guard !confirming else { return }
            selected = clear ? [] : Set(choices.map(\.id))
          }
          .buttonStyle(.borderless)
          .disabled(clear && selected.isEmpty)
          .accessibilityIdentifier("sync.selectAllNew")
        }
        .padding()
        .background(.regularMaterial)
      }
      .scrollContentBackground(.hidden)
      .background { RaiunSettingsBackground() }
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
        ToolbarItem(placement: .confirmationAction) {
          Button("Review") { confirming = true }
            .accessibilityIdentifier("sync.reviewSelected")
            .disabled(!ready || !permits(selected))
        }
      }
      .navigationDestination(isPresented: $confirming) {
        confirmation(choices.filter { selected.contains($0.id) })
      }
    }
    .privacySensitive()
  }

  private func confirmation(_ subset: [Choice]) -> some View {
    let confirmed = Set(subset.map(\.id))
    return List {
      FolderSyncLabels(pair: pair, path: path).raiunSettingsRowSurface()
      Section {
        ForEach(subset) { choice in row(choice).raiunSettingsRowSurface() }
      } header: {
        Text("\(subset.count) selected")
      } footer: {
        warning(subset)
      }
      Button(action) {
        guard ready, confirming, confirmed == selected, permits(confirmed) else { return }
        apply(subset)
      }
      .accessibilityIdentifier("sync.copyNew")
      .disabled(!ready || !permits(confirmed))
      .raiunSettingsRowSurface()
    }
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .navigationTitle("Review changes")
    .navigationBarTitleDisplayMode(.inline)
    .privacySensitive()
  }
}
