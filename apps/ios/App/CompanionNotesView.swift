import RaiunCore
import SwiftUI

struct CompanionNotesView: View {
  let session: CompanionNotesSession

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @State private var refresh = UUID()
  @State private var notes: [CompanionNoteSummary]?
  @State private var error: LocalizedStringKey?
  @State private var search = ""
  @State private var category = Category.all
  @State private var favorites = false
  @State private var editor: Editor?
  @State private var saved = false
  @State private var saveCheck = SaveCheck.loading
  @State private var pendingCheck: Check?
  @State private var checkMessage: LocalizedStringKey?

  private enum SaveCheck {
    case loading, clear
    case pending(CompanionNoteSaveEvidence)
    case unavailable
  }

  private struct Check: Identifiable {
    let id = UUID()
    let evidenceID: UUID
  }

  private var canCreate: Bool {
    if case .clear = saveCheck { return current && notes != nil && pendingCheck == nil }
    return false
  }

  private enum Category: Hashable {
    case all, uncategorized
    case named(String)
  }

  private struct Editor: Identifiable {
    let id = UUID()
    let noteID: Int64?
  }

  private var current: Bool {
    // Observe changes to the store even when this list has no network request running.
    phase == .active && store.contentIsReady && session.isCurrent
  }

  var body: some View {
    let request = refresh
    NavigationStack {
      List {
        if current {
          Text(verbatim: session.accountLabel).font(.subheadline).foregroundStyle(.secondary)
          Text("Save before leaving Raiun. Unsaved changes are lost when you leave.")
            .font(.footnote).foregroundStyle(.secondary)
          if saved { Label("Note saved", systemImage: "checkmark.circle") }
          saveCheckSection
          if let notes {
            filters(notes)
            results(notes)
          } else if let error {
            Text(error)
          } else {
            ProgressView("Loading notes…")
          }
        }
      }
      .navigationTitle("Server Notes")
      .navigationBarTitleDisplayMode(.inline)
      .searchable(text: $search, prompt: "Search notes")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { close() }
        }
        ToolbarItemGroup(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise") {
            saved = false
            reload()
          }
          .disabled(!current)
          Button("New note", systemImage: "square.and.pencil") {
            guard canCreate else { return }
            editor = Editor(noteID: nil)
          }
          .disabled(!canCreate)
        }
      }
    }
    .sheet(item: $editor) { target in
      CompanionNoteSheet(
        session: session, noteID: target.noteID, canCreate: canCreate,
        didBecomeUncertain: refreshSaveCheck
      ) {
        guard current else { return }
        editor = nil
        saved = true
        refreshSaveCheck()
        reload()
      }
    }
    .privacySensitive()
    .task(id: request) { await load(request) }
    .task(id: pendingCheck?.id) {
      if let pendingCheck { await verify(pendingCheck) }
    }
    .onChange(of: current) { _, valid in if !valid { close() } }
    .onDisappear {
      if editor == nil { session.invalidate() }
    }
  }

  @ViewBuilder private var saveCheckSection: some View {
    switch saveCheck {
    case .loading, .clear:
      EmptyView()
    case .unavailable:
      Section {
        Text("The saved-note check could not be read. Unlock this device and try again.")
        Button("Retry", action: refreshSaveCheck)
      }
    case .pending(let evidence):
      Section {
        Text("A copy may already exist. Check the save before creating another note.")
        LabeledContent("Proposed title") { Text(verbatim: evidence.title).textSelection(.enabled) }
        if pendingCheck != nil {
          ProgressView("Checking saved note…")
        } else {
          Button("Check save") {
            guard current, editor == nil else { return }
            checkMessage = nil
            pendingCheck = Check(evidenceID: evidence.id)
          }
        }
        if let checkMessage { Text(checkMessage).font(.footnote) }
      }
    }
  }

  private func refreshSaveCheck() {
    guard current else { return }
    do {
      saveCheck = try session.pendingSave().map(SaveCheck.pending) ?? .clear
    } catch {
      saveCheck = .unavailable
    }
  }

  private func verify(_ check: Check) async {
    guard current, pendingCheck?.id == check.id else { return }
    defer { if pendingCheck?.id == check.id { pendingCheck = nil } }
    do {
      let confirmed = try await session.verifyCreated(id: check.evidenceID)
      guard current, !Task.isCancelled, pendingCheck?.id == check.id else { return }
      refreshSaveCheck()
      if confirmed {
        saved = true
        reload()
      } else {
        checkMessage = "No matching saved note was verified. You can check again later."
      }
    } catch {
      guard current, !Task.isCancelled, pendingCheck?.id == check.id else { return }
      refreshSaveCheck()
      checkMessage = "Couldn’t verify the save. Check your connection and try again."
    }
  }

  private func filters(_ notes: [CompanionNoteSummary]) -> some View {
    Section {
      Picker("Category", selection: $category) {
        Text("All categories").tag(Category.all)
        if notes.contains(where: { $0.category.isEmpty }) {
          Text("Uncategorized").tag(Category.uncategorized)
        }
        ForEach(categoryNames(notes), id: \.self) { name in
          Text(verbatim: name).tag(Category.named(name))
        }
      }
      Toggle("Favorites only", isOn: $favorites)
    }
  }

  @ViewBuilder
  private func results(_ notes: [CompanionNoteSummary]) -> some View {
    let shown = notes.filter(matches).sorted {
      let order = $0.title.localizedStandardCompare($1.title)
      return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
    }
    if notes.isEmpty {
      Text("No notes yet")
    } else if shown.isEmpty {
      Text("No matching notes")
    } else {
      ForEach(shown) { note in
        Button {
          guard current, editor == nil else { return }
          editor = Editor(noteID: note.id)
        } label: {
          VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: note.title).font(.body)
            if !note.category.isEmpty {
              Text(verbatim: note.category).font(.subheadline).foregroundStyle(.secondary)
            }
            if note.favorite {
              Label("Favorite", systemImage: "star.fill").font(.caption)
            }
          }
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
  }

  private func categoryNames(_ notes: [CompanionNoteSummary]) -> [String] {
    Set(notes.map(\.category).filter { !$0.isEmpty })
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  private func matches(_ note: CompanionNoteSummary) -> Bool {
    guard !favorites || note.favorite else { return false }
    switch category {
    case .all: break
    case .uncategorized: guard note.category.isEmpty else { return false }
    case .named(let name): guard note.category == name else { return false }
    }
    let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
    return query.isEmpty || note.title.localizedStandardContains(query)
      || note.category.localizedStandardContains(query)
  }

  private func reload() {
    notes = nil
    error = nil
    refresh = UUID()
  }

  private func load(_ request: UUID) async {
    guard current, request == refresh else { return }
    refreshSaveCheck()
    do {
      let result = try await session.list()
      guard current, request == refresh, !Task.isCancelled else { return }
      switch category {
      case .all: break
      case .uncategorized:
        if !result.contains(where: { $0.category.isEmpty }) { category = .all }
      case .named(let name):
        if !result.contains(where: { $0.category == name }) { category = .all }
      }
      notes = result
      refreshSaveCheck()
    } catch {
      guard current, request == refresh, !Task.isCancelled else { return }
      switch error as? CloudError {
      case .http(404), .http(405), .http(501):
        self.error = "Native Notes is unavailable on this server. Open Notes in the browser."
      default:
        self.error = "Couldn’t load notes. Check your connection and refresh."
      }
    }
  }

  private func close() {
    session.invalidate()
    editor = nil
    notes = nil
    saveCheck = .loading
    pendingCheck = nil
    checkMessage = nil
    search = ""
    dismiss()
  }
}
