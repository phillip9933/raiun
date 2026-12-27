import RaiunCore
import SwiftUI

struct CompanionNoteSheet: View {
  let session: CompanionNotesSession
  let noteID: Int64?
  let canCreate: Bool
  let didBecomeUncertain: @MainActor () -> Void
  let didSave: @MainActor () -> Void

  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @State private var note: CompanionNote?
  @State private var loadFailed = false
  @State private var editing = false
  @State private var busy = false
  @State private var dirty = false
  @State private var uncertainSave = false
  @State private var confirmsDiscard = false

  fileprivate static let uncertainSaveMessage: LocalizedStringKey =
    "Couldn’t verify the save. Use Check save here or in Server Notes."

  private var needsDiscardConfirmation: Bool { dirty || uncertainSave }

  var body: some View {
    NavigationStack {
      Group {
        if phase == .active, session.isCurrent {
          if noteID == nil || editing {
            CompanionNoteForm(
              original: note, session: session, busy: $busy, dirty: $dirty,
              didBecomeUncertain: {
                uncertainSave = true
                didBecomeUncertain()
              },
              didSave: {
                uncertainSave = false
                didSave()
              })
          } else if let note {
            noteView(note)
          } else if loadFailed {
            ContentUnavailableView(
              "Couldn’t open note", systemImage: "note.text",
              description: Text("Return to Notes and refresh before trying again."))
          } else {
            ProgressView("Opening note…")
          }
        }
      }
      .navigationTitle(sheetTitle)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") {
            if needsDiscardConfirmation { confirmsDiscard = true } else { dismiss() }
          }
          .disabled(busy)
        }
      }
    }
    .interactiveDismissDisabled(busy || needsDiscardConfirmation)
    .confirmationDialog(
      "Discard changes?", isPresented: $confirmsDiscard, titleVisibility: .visible
    ) {
      Button("Discard changes", role: .destructive) { dismiss() }
      Button("Keep editing", role: .cancel) {}
    } message: {
      if uncertainSave { Text(Self.uncertainSaveMessage) }
    }
    .privacySensitive()
    .task { await load() }
    .onChange(of: phase) { _, value in
      if value != .active {
        note = nil
        dismiss()
      }
    }
  }

  private var sheetTitle: LocalizedStringKey {
    if noteID == nil { return "New note" }
    if editing { return "Edit a copy" }
    return "Note"
  }

  private func noteView(_ note: CompanionNote) -> some View {
    List {
      Section {
        Text(verbatim: note.summary.title).font(.headline)
          .accessibilityAddTraits(.isHeader)
        if !note.summary.category.isEmpty {
          LabeledContent("Category") { Text(verbatim: note.summary.category) }
        }
        if canCreate {
          Button("Edit a copy", systemImage: "doc.on.doc") { editing = true }
        }
      }
      Section {
        if note.content.isEmpty {
          Text("This note is empty.").foregroundStyle(.secondary)
        } else {
          MarkdownEditorPreview(blocks: MarkdownPreviewBlock.render(note.content))
        }
      }
    }
  }

  private func load() async {
    guard let noteID, phase == .active, session.isCurrent else { return }
    do {
      let result = try await session.read(id: noteID)
      guard session.isCurrent, !Task.isCancelled else { return }
      note = result
    } catch {
      guard session.isCurrent, !Task.isCancelled else { return }
      loadFailed = true
    }
  }
}

private struct CompanionNoteForm: View {
  let session: CompanionNotesSession
  let didBecomeUncertain: @MainActor () -> Void
  let didSave: @MainActor () -> Void
  private let initialInput: Input
  @Binding private var busy: Bool
  @Binding private var dirty: Bool
  @State private var input: Input
  @State private var issue: LocalizedStringKey?
  @State private var proposal: CompanionNoteDraft?
  @State private var pending: Operation?
  @State private var verificationNeeded = false
  @State private var checkingEvidence: CompanionNoteSaveEvidence?
  @State private var markdownPreview: [MarkdownPreviewBlock]?
  @FocusState private var editingText: Bool

  private struct Input: Equatable {
    var title: String
    var category: String
    var content: String

    // Canonically equivalent Unicode text can still produce a different file on the server.
    static func == (left: Self, right: Self) -> Bool {
      left.title.utf8.elementsEqual(right.title.utf8)
        && left.category.utf8.elementsEqual(right.category.utf8)
        && left.content.utf8.elementsEqual(right.content.utf8)
    }
  }

  private struct Operation {
    enum Action {
      case save(CompanionNoteDraft)
      case check(UUID)
    }
    let id = UUID()
    let action: Action

    var checking: Bool {
      if case .check = action { return true }
      return false
    }
  }

  init(
    original: CompanionNote?, session: CompanionNotesSession, busy: Binding<Bool>,
    dirty: Binding<Bool>,
    didBecomeUncertain: @escaping @MainActor () -> Void, didSave: @escaping @MainActor () -> Void
  ) {
    self.session = session
    self.didBecomeUncertain = didBecomeUncertain
    self.didSave = didSave
    _busy = busy
    _dirty = dirty
    initialInput = Input(
      title: CompanionNoteDraft.suggestedCopyTitle(for: original?.summary.title ?? ""),
      category: original?.summary.category ?? "",
      content: original?.content ?? "")
    _input = State(initialValue: initialInput)
  }

  var body: some View {
    let operation = pending
    Form {
      Section {
        TextField("Title", text: $input.title)
        TextField("Category (optional)", text: $input.category)
      }
      .disabled(fieldsLocked)
      Text("Save before leaving Raiun. Unsaved changes are lost when you leave.").font(.footnote)
      noteTextSection
      if let issue {
        Text(issue)
      }
      if let operation {
        let label: LocalizedStringKey = operation.checking ? "Checking saved note…" : "Saving note…"
        ProgressView(label)
      } else if let proposal {
        Section("Proposed title") {
          Text(verbatim: proposal.title).textSelection(.enabled)
          Text("Raiun adds a unique ending to the title when saving a new note.")
            .font(.subheadline).foregroundStyle(.secondary)
          Button("Save as new server note") { start(.save(proposal)) }
            .buttonStyle(.borderedProminent)
          Button("Cancel") { self.proposal = nil }
        }
      } else if verificationNeeded {
        if let checkingEvidence {
          LabeledContent("Proposed title") { Text(verbatim: checkingEvidence.title) }
          Button("Check save") { start(.check(checkingEvidence.id)) }
        } else {
          Text("Close this editor to check the save in Server Notes.")
        }
      } else {
        Text("Use one category name or leave it blank.")
          .font(.subheadline).foregroundStyle(.secondary)
        Button("Review note") { prepare() }.buttonStyle(.borderedProminent)
      }
    }
    .privacySensitive()
    .onChange(of: input) { _, value in dirty = value != initialInput }
    .task(id: operation?.id) { if let operation { await run(operation) } }
  }

  private var fieldsLocked: Bool { proposal != nil || busy || verificationNeeded }

  private var noteTextSection: some View {
    Section("Note text") {
      Button(markdownPreview == nil ? "Preview" : "Source") {
        if markdownPreview != nil {
          markdownPreview = nil
        } else if CompanionNoteDraft.isValidContent(input.content) {
          editingText = false
          markdownPreview = MarkdownPreviewBlock.render(input.content)
        }
      }
      .disabled(
        fieldsLocked
          || (markdownPreview == nil && !CompanionNoteDraft.isValidContent(input.content)))
      if let markdownPreview {
        VStack(alignment: .leading, spacing: 12) {
          MarkdownEditorPreview(blocks: markdownPreview)
        }
      } else {
        TextEditor(text: $input.content)
          .focused($editingText)
          .accessibilityLabel("Note text")
          .frame(minHeight: 176)
          .disabled(fieldsLocked)
      }
    }
  }

  private func prepare() {
    guard session.isCurrent, !busy, !verificationNeeded else { return }
    issue = nil
    do {
      proposal = try CompanionNoteDraft.prepare(
        title: input.title, category: input.category, content: input.content)
    } catch {
      issue = "Enter a title and check the category and text length."
    }
  }

  private func start(_ action: Operation.Action) {
    guard session.isCurrent, !busy else { return }
    switch action {
    case .save(let draft):
      guard proposal?.id == draft.id, !verificationNeeded else { return }
    case .check(let id):
      guard verificationNeeded, checkingEvidence?.id == id else { return }
    }
    busy = true
    issue = nil
    pending = Operation(action: action)
  }

  private func run(_ operation: Operation) async {
    guard isCurrent(operation) else { return }
    do {
      let verified: Bool
      switch operation.action {
      case .check(let id):
        verified = try await session.verifyCreated(id: id)
      case .save(let draft):
        _ = try await session.create(draft)
        verified = true
      }
      guard isCurrent(operation) else { return }
      finish()
      if verified {
        dirty = false
        didSave()
      } else {
        issue = "No matching saved note was verified. You can check again later."
      }
    } catch {
      guard isCurrent(operation) else { return }
      finish()
      if operation.checking || error as? CompanionNotesError == .saveUncertain {
        verificationNeeded = true
        checkingEvidence = try? session.pendingSave()
        issue = CompanionNoteSheet.uncertainSaveMessage
        didBecomeUncertain()
      } else {
        issue = "Couldn’t save the note. Check your connection and review it again."
      }
    }
  }

  private func isCurrent(_ operation: Operation) -> Bool {
    session.isCurrent && pending?.id == operation.id && !Task.isCancelled
  }

  private func finish() {
    pending = nil
    proposal = nil
    busy = false
  }
}
