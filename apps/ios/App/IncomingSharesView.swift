import Darwin
import RaiunCore
import SwiftUI

enum IncomingShareInbox {
  private static let groupIdentifier = "group.app.raiun.ios.share"

  static func existingDirectory() -> URL? {
    guard
      let group = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: groupIdentifier)
    else { return nil }
    // Resolve only the system-provided container. ShareHandoffStore checks the child without following links.
    guard let canonicalPath = Darwin.realpath(group.path, nil) else { return nil }
    defer { free(canonicalPath) }
    let root = URL(fileURLWithPath: String(cString: canonicalPath), isDirectory: true)
      .appendingPathComponent("IncomingFiles", isDirectory: true)
    var directory = ObjCBool(false)
    guard FileManager.default.fileExists(atPath: root.path, isDirectory: &directory),
      directory.boolValue
    else { return nil }
    return root
  }
}

struct IncomingSharesView: View {
  @Environment(\.raiunTheme) private var theme
  let destination: OrdinaryFolderDestination
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @State private var inbox: ShareHandoffStore?
  @State private var items: [ShareHandoffMetadata] = []
  @State private var selected: ShareHandoffMetadata?
  @State private var loading = true
  @State private var failed = false
  @State private var closed = false

  private var current: Bool {
    !closed && scenePhase == .active && store.folderDestinationIsCurrent(destination)
  }

  var body: some View {
    NavigationStack {
      List {
        if current {
          Section {
            Text(verbatim: destination.session.account.displayName)
            Text(verbatim: destination.space.name)
            Text(verbatim: destination.folderName)
          } header: {
            Text("Upload destination")
          }
          if loading {
            ProgressView("Checking shared files…")
          } else if failed {
            Text("Shared files could not be opened. Check device storage and reopen this screen.")
              .fixedSize(horizontal: false, vertical: true)
          } else if items.isEmpty {
            Text("Share a file with Raiun from another app, then return here to upload it.")
              .fixedSize(horizontal: false, vertical: true)
          } else {
            ForEach(items, id: \.id) { file in
              Button {
                selected = file
              } label: {
                VStack(alignment: .leading, spacing: 4) {
                  Text(verbatim: file.filename).fixedSize(horizontal: false, vertical: true)
                  Text(
                    verbatim: ByteCountFormatter.string(
                      fromByteCount: file.length, countStyle: .file)
                  )
                  .font(.caption).foregroundStyle(theme.mutedText)
                }
                .frame(minHeight: 44, alignment: .leading)
              }
            }
          }
        }
      }
      .navigationTitle("Shared with Raiun")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close", action: close) }
      }
      .confirmationDialog(
        "Upload this file?",
        isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
        titleVisibility: .visible, presenting: selected
      ) { file in
        Button("Upload") { submit(file) }
        Button("Cancel", role: .cancel) {}
      } message: { file in
        Text("Upload \(file.filename) to \(destination.folderName).")
      }
    }
    .task(id: current) { if current { await load() } }
    .onChange(of: current) { _, available in if !available && !closed { close() } }
    .onDisappear { clear() }
  }

  private func load() async {
    guard current, let directory = IncomingShareInbox.existingDirectory() else {
      loading = false
      return
    }
    let read = Task.detached(priority: .utility) {
      let inbox = try ShareHandoffStore(privateRoot: directory)
      return (inbox, try inbox.pending())
    }
    defer { loading = false }
    do {
      let (source, pending) = try await withTaskCancellationHandler {
        try await read.value
      } onCancel: {
        read.cancel()
      }
      guard !Task.isCancelled, current else { return }
      inbox = source
      items = pending
    } catch {
      if current && !Task.isCancelled { failed = true }
    }
  }

  private func submit(_ file: ShareHandoffMetadata) {
    guard current, let inbox, items.contains(where: { $0.id == file.id }) else { return }
    do {
      try store.uploadIncomingShare(file, from: inbox, destination: destination)
      close()
    } catch {
      failed = true
      selected = nil
    }
  }

  private func close() {
    clear()
    dismiss()
  }

  private func clear() {
    closed = true
    inbox = nil
    items = []
    selected = nil
  }
}
