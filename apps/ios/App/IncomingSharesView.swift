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
  @State private var reader: ShareHandoffStore.PendingReader?
  @State private var request = UUID()
  @State private var skipped = false
  @State private var advanced = false
  @State private var items: [ShareHandoffMetadata] = []
  @State private var selected: ShareHandoffMetadata?
  @State private var loading = true
  @State private var failed = false
  @State private var uploadFailed = false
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
          } else if items.isEmpty && !skipped && !advanced && reader == nil {
            Text("Share a file with Raiun from another app, then return here to upload it.")
              .fixedSize(horizontal: false, vertical: true)
          } else {
            if uploadFailed {
              Text("The upload could not be queued. Check the destination and your sign-in.")
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("incoming-shares.upload-error")
            }
            if skipped {
              Text("Some shared files could not be read. They were left in place.")
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("incoming-shares.incomplete")
            } else if items.isEmpty {
              Text("No files match this review.")
            }
            ForEach(items, id: \.id) { file in
              Button {
                uploadFailed = false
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
            if reader != nil {
              Button("Next page") { requestPage(restart: false) }
                .accessibilityIdentifier("incoming-shares.next")
            }
          }
        }
      }
      .navigationTitle("Shared with Raiun")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close", action: close) }
        ToolbarItem(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise") { requestPage(restart: true) }
            .disabled(!current || loading || selected != nil)
        }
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
    .task(id: current ? request : nil) { if current { await load(request) } }
    .onChange(of: current) { _, available in if !available && !closed { close() } }
    .onDisappear { clear() }
  }

  private func requestPage(restart: Bool) {
    guard current, !loading, selected == nil, restart || reader != nil else { return }
    if restart {
      inbox = nil
      reader = nil
      skipped = false
    }
    advanced = !restart
    items = []
    failed = false
    uploadFailed = false
    loading = true
    request = UUID()
  }

  private func load(_ id: UUID) async {
    guard current, request == id, !Task.isCancelled else { return }
    guard let directory = IncomingShareInbox.existingDirectory() else {
      failed = advanced
      reader = nil
      loading = false
      return
    }
    let existing = inbox
    let continuation = reader
    let read = Task.detached(priority: .utility) {
      try Task.checkCancellation()
      let inbox = try existing ?? ShareHandoffStore(privateRoot: directory)
      let cursor = continuation ?? inbox.pendingReader()
      return (inbox, cursor, try await cursor.next())
    }
    defer { if request == id { loading = false } }
    do {
      let (source, cursor, page) = try await withTaskCancellationHandler {
        try await read.value
      } onCancel: {
        read.cancel()
      }
      guard !Task.isCancelled, current, request == id else { return }
      inbox = source
      items = page.items
      reader = page.hasMore ? cursor : nil
      skipped = skipped || page.skipped > 0
    } catch {
      if current && !Task.isCancelled && request == id {
        reader = nil
        failed = true
      }
    }
  }

  private func submit(_ file: ShareHandoffMetadata) {
    guard current, !loading, let inbox, items.contains(where: { $0.id == file.id }) else { return }
    do {
      try store.uploadIncomingShare(file, from: inbox, destination: destination)
      close()
    } catch {
      uploadFailed = true
      selected = nil
      AccessibilityNotification.Announcement(
        String(localized: "The upload could not be queued. Check the destination and your sign-in.")
      ).post()
    }
  }

  private func close() {
    clear()
    dismiss()
  }

  private func clear() {
    closed = true
    reader = nil
    inbox = nil
    items = []
    selected = nil
  }
}
