#if RAIUN_VAULT_LINKED
  import RaiunCore
  import SwiftUI

  struct VaultTextEditorView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var model: EncryptedSpaceBrowser
    let presentation: UUID
    let id: UUID
    @State private var selectingPage = false
    @State private var requestedPage = ""
    @State private var rejection: LocalizedStringKey?
    @State private var preview = false
    @State private var previewPages: [String] = []
    @State private var confirmation: Confirmation?
    @FocusState private var sourceFocused: Bool

    private enum Confirmation {
      case apply(UUID)
      case discard(UUID)
      case close(UUID)
      case saveAs(VaultTextSaveAsReview)

      var title: LocalizedStringKey {
        switch self {
        case .apply: "Save to vault?"
        case .discard: "Discard encrypted draft?"
        case .close: "Save changes before closing?"
        case .saveAs: "Save encrypted copy?"
        }
      }
    }

    private var edit: VaultTextEditorSession? {
      guard let session = model.editor(presentation, in: store), session.id == id else {
        return nil
      }
      return session
    }

    private func text(on token: UUID) -> Binding<String> {
      Binding(
        get: {
          guard let edit, edit.source.pageID == token else { return "" }
          return edit.source.current
        },
        set: { next in
          guard let current = edit, current.source.pageID == token, current.canEdit, !preview
          else { return }
          if model.changeEditorText(
            next, page: token, session: id, presentation: presentation, in: store)
          {
            rejection = nil
          } else {
            if !current.source.fits(next) {
              rejection =
                current.isOnlineText
                ? "This page or file is too large. Shorten the text before continuing."
                : "The editor supports files up to 256 KiB."
            } else {
              rejection = "The text contains unsupported characters."
            }
          }
        })
    }

    private func navigation(_ source: VaultTextSourcePages) -> some View {
      HStack {
        Button {
          move(to: source.index - 1, from: source.pageID)
        } label: {
          Image(systemName: "chevron.left").frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Previous page")
        .accessibilityIdentifier("vault.editor.previous")
        .disabled(source.index == 0)
        Spacer(minLength: 4)
        Button {
          requestedPage = String(source.index + 1)
          selectingPage = true
        } label: {
          Text("Page \(source.index + 1) of \(source.count)")
            .font(.footnote.monospacedDigit()).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true).frame(minHeight: 44)
        }
        .accessibilityHint("Go to page")
        .alert("Go to page", isPresented: $selectingPage) {
          TextField("Page", text: $requestedPage).keyboardType(.numberPad)
          Button("Go") {
            if let page = Int(requestedPage), (1...source.count).contains(page) {
              move(to: page - 1, from: source.pageID)
            }
          }.disabled(!(1...source.count).contains(Int(requestedPage) ?? 0))
          Button("Cancel", role: .cancel) {}
        } message: {
          Text("Find, Undo and Select all apply to the current page.")
        }
        Spacer(minLength: 4)
        Button {
          move(to: source.index + 1, from: source.pageID)
        } label: {
          Image(systemName: "chevron.right").frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Next page")
        .accessibilityIdentifier("vault.editor.next")
        .disabled(source.index + 1 >= source.count)
      }
      .buttonStyle(.borderless)
    }

    private func move(to page: Int, from token: UUID) {
      guard !preview, edit?.source.pageID == token else { return }
      sourceFocused = false
      rejection = nil
      model.moveEditor(to: page, from: token, session: id, presentation: presentation, in: store)
    }

    var body: some View {
      if let edit {
        VStack(alignment: .leading, spacing: 12) {
          let markdown = MarkdownPreviewBlock.supports(fileName: edit.name)
          if !sourceFocused {
            Text(verbatim: edit.name)
              .font(.headline)
              .lineLimit(2)
              .truncationMode(.middle)
              .accessibilityLabel(Text(verbatim: edit.name))
              .accessibilityAddTraits(.isHeader)
            if edit.isSnapshot {
              Text("Save a draft here. To update the original, open it in the vault when online.")
                .font(.footnote)
            }
            if edit.isOnlineText {
              Text(
                "Unsaved edits are lost if Raiun locks or closes. Save an encrypted draft and reopen this file online to continue."
              )
              .font(.footnote)
            } else if edit.hasEdits {
              Text("Save before leaving Raiun. Unsaved changes are lost when you leave.")
                .font(.footnote)
            }
            if let status = edit.status { Text(message(status)).font(.footnote) }
            if let result = edit.saveAsResult { Text(saveAsMessage(result)).font(.footnote) }
            if markdown {
              Button(
                preview
                  ? "Source"
                  : edit.isOnlineText ? "Preview this page" : "Preview"
              ) {
                if preview {
                  clearPreview()
                } else if let pages = VaultMarkdownPreviewPages.pages(
                  for: edit.isOnlineText ? edit.source.current : edit.source.fullText)
                {
                  previewPages = pages
                  preview = true
                }
              }
              .disabled(edit.busy)
            }
            if !preview && edit.source.count > 1 {
              navigation(edit.source).disabled(edit.busy)
            }
          }
          if !preview {
            if edit.hasEdits && edit.source.isEmpty {
              Label("Enter text to save this encrypted draft.", systemImage: "info.circle")
                .font(.footnote).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("vault.editor.empty")
            }
            if let rejection { Text(rejection).font(.footnote) }
          }
          if edit.localSaveFailed {
            Text("The encrypted draft could not be saved or removed.")
              .font(.footnote)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("vault.editor.local-save-error")
          }
          if edit.busy {
            ProgressView().accessibilityIdentifier("vault.editor.progress")
          }
          if sourceFocused {
            HStack {
              if edit.hasEdits {
                Button("Save encrypted draft") {
                  model.saveTextDraft(id, presentation: presentation, in: store)
                }.disabled(!edit.canSave)
              } else if let status = edit.status {
                Text(message(status)).font(.footnote)
              }
              Spacer()
              Button {
                sourceFocused = false
              } label: {
                Text("Done").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
              }
              .accessibilityIdentifier("vault.editor.keyboard-done")
            }
          }
          VaultSourceField(
            source: text(on: edit.source.pageID), enabled: edit.canEdit,
            markdown: markdown,
            previewPages: preview && markdown ? previewPages : nil,
            focused: $sourceFocused
          )
          .id(edit.source.pageID)
          if !sourceFocused {
            ViewThatFits(in: .horizontal) {
              HStack { actions(edit) }.fixedSize(horizontal: true, vertical: false)
              VStack(alignment: .leading) { actions(edit) }
            }
          }
        }
        .padding()
        .privacySensitive()
        .onDisappear {
          sourceFocused = false
          rejection = nil
          confirmation = nil
          clearPreview()
        }
        .alert(
          confirmation?.title ?? "Save changes before closing?",
          isPresented: Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }),
          presenting: confirmation
        ) { action in
          switch action {
          case .apply(let revision):
            Button("Save to vault") {
              model.applyTextDraft(id, revision: revision, presentation: presentation, in: store)
            }
          case .discard(let revision):
            Button("Discard", role: .destructive) {
              model.discardTextDraft(id, revision: revision, presentation: presentation, in: store)
            }
          case .close(let revision):
            Button("Save encrypted draft") {
              model.saveTextDraft(id, closing: revision, presentation: presentation, in: store)
            }
            .disabled(!edit.canSave(closing: revision))
            Button("Discard unsaved edits", role: .destructive) {
              model.closeEditor(id, discarding: revision, presentation: presentation, in: store)
            }
          case .saveAs(let approved):
            Button("Save as") {
              model.saveTextAs(approved, presentation: presentation, in: store)
            }
          }
          if case .close = action {
            Button("Keep editing", role: .cancel) {}
          } else {
            Button("Cancel", role: .cancel) {}
          }
        } message: { action in
          switch action {
          case .close where edit.source.isEmpty:
            Text("Enter text to save this encrypted draft.")
          case .apply:
            Text("Raiun replaces the file only if its saved cloud version still matches.")
          case .saveAs(let approved):
            Text(
              "Raiun will save “\(approved.target.name)” in this vault folder. The original and the draft stay in place. A server without atomic creation can still overwrite a file during a concurrent write."
            )
          default:
            EmptyView()
          }
        }
      }
    }

    private func clearPreview() {
      preview = false
      previewPages = []
    }

    @ViewBuilder private func actions(_ edit: VaultTextEditorSession) -> some View {
      Button("Back to folder") {
        if edit.hasEdits { confirmation = .close(edit.source.revision) } else { close() }
      }
      .disabled(edit.busy)
      Button("Save encrypted draft") {
        model.saveTextDraft(id, presentation: presentation, in: store)
      }
      .disabled(!edit.canSave)
      .accessibilityIdentifier("vault.editor.save-draft")
      if let saved = edit.saved {
        if !edit.isSnapshot {
          Button("Save to vault") { confirmation = .apply(saved.id) }
            .disabled(!edit.canApply)
            .accessibilityIdentifier("vault.editor.apply")
        }
        Menu("More editor actions") {
          if !edit.isSnapshot && !edit.isOnlineText {
            Button("Save as") {
              if let approved = model.prepareTextSaveAs(id, presentation: presentation, in: store) {
                confirmation = .saveAs(approved)
              }
            }
            .disabled(!edit.canSaveAs)
            .accessibilityIdentifier("vault.editor.save-as")
          }
          Button("Discard encrypted draft", role: .destructive) {
            confirmation = .discard(saved.id)
          }
        }
        .disabled(edit.busy || edit.hasEdits)
      }
    }

    private func close() {
      model.closeEditor(id, presentation: presentation, in: store)
    }

    private func message(_ status: VaultTextEditorSession.Status) -> LocalizedStringKey {
      switch status {
      case .draftSaved: "Encrypted draft saved on this device."
      case .baseChanged:
        "The cloud file changed. The encrypted draft is still available on this device."
      case .reviewRequired:
        "Couldn’t confirm the vault save. The draft is kept. Check the cloud file before trying again."
      case .applied: "Saved to vault."
      case .appliedDraftRetained: "Saved to vault. The encrypted draft is still on this device."
      }
    }

    private func saveAsMessage(_ result: VaultTextSaveAsResult) -> LocalizedStringKey {
      switch result {
      case .saved: "Encrypted copy saved."
      case .reviewRequired:
        "Raiun already attempted to save this draft as a copy. Check the vault folder for the result."
      case .failed: "Couldn’t save the encrypted copy. The draft is still on this device."
      }
    }
  }

  /// Selection offsets and undo history belong only to this mounted page.
  private struct VaultSourceField: View {
    @Binding var source: String
    let enabled: Bool
    let markdown: Bool
    let previewPages: [String]?
    let focused: FocusState<Bool>.Binding
    @State private var selection: TextSelection?
    @State private var history = DocumentEditorHistory()

    private var text: Binding<String> {
      Binding(
        get: { source },
        set: { next in
          let previous = source
          source = next
          guard source.utf8.elementsEqual(next.utf8) else { return }
          history.edit(
            currentText: previous, currentSelection: history.field.selection, nextText: next,
            nextSelection: DocumentEditorHistory.selectionOffsets(selection, in: next))
        })
    }

    var body: some View {
      VStack(alignment: .leading, spacing: 8) {
        if let previewPages {
          VaultMarkdownPreview(pages: previewPages, identifier: "vault.editor.preview")
        } else {
          DocumentEditorTools(
            text: text, selection: $selection, history: $history, markdown: markdown,
            enabled: enabled, identifier: "vault.editor"
          ) { state in
            source = state.text
            guard source.utf8.elementsEqual(state.text.utf8) else { return }
            selection = DocumentEditorHistory.textSelection(state.selection, in: state.text)
          }
          TextEditor(text: text, selection: $selection)
            .font(.system(.body, design: .monospaced))
            .focused(focused)
            .frame(minHeight: 80)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .disabled(!enabled)
            .accessibilityLabel("File text")
            .accessibilityIdentifier("vault.editor.source")
        }
      }
      .onAppear { history.reset(text: source) }
      .onChange(of: selection) { _, value in
        history.updateSelection(
          text: source, selection: DocumentEditorHistory.selectionOffsets(value, in: source))
      }
      .onDisappear {
        selection = nil
        history.reset(text: "")
      }
    }
  }
#endif
