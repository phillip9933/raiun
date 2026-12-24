import RaiunCore
import SwiftUI

struct SendDraftView: View {
  let review: EditorDraftHandoff

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @Environment(\.isSceneCaptured) private var captured
  @State private var operation: Task<Void, Never>?
  @State private var result: DraftHandoffCode?
  @State private var failed = false
  @State private var closed = false

  private var admitted: Bool {
    !closed && phase == .active && !captured && review.isCurrent(in: store)
  }

  var body: some View {
    NavigationStack {
      Form {
        if admitted {
          if let result {
            Section {
              Text(verbatim: result.code)
                .font(.title3.monospaced())
                .fixedSize(horizontal: false, vertical: true)
                .privacySensitive()
              Text(
                "Open \(result.filename) in Personal on your other device with the same account. Enter this code there. Keep it separate from the file."
              )
            }
            Section {
              Text(
                "This code won’t be shown again. The encrypted file stays in Personal until you delete it."
              )
            }
          } else if failed {
            Text("The encrypted copy could not be confirmed.")
            Text("Check Transfers and the destination for the files that were sent.")
          } else {
            Section {
              Text(
                "The encrypted copy in Personal includes your current edits, even if you haven’t saved them. The original stays unchanged. Use the code on the next screen to open the copy on another device."
              )
              if operation != nil {
                ProgressView()
              } else {
                Button("Create encrypted copy", action: send)
                  .accessibilityIdentifier("draft-handoff.confirm")
              }
            }
          }
        }
      }
      .navigationTitle(Text(title))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(closeLabel, action: close)
        }
      }
    }
    .interactiveDismissDisabled(operation != nil || result != nil)
    .privacySensitive()
    .onChange(of: admitted, initial: true) { _, allowed in
      if !allowed { close() }
    }
    .onDisappear { clear() }
  }

  private var title: LocalizedStringKey {
    result == nil ? "Continue on another device" : "Your draft code"
  }

  private var closeLabel: LocalizedStringKey { result == nil && !failed ? "Cancel" : "Done" }

  private func send() {
    guard admitted, operation == nil, result == nil, !failed else { return }
    operation = Task { @MainActor in
      defer { operation = nil }
      do {
        let code = try await review.send(in: store)
        guard admitted, !Task.isCancelled else { return }
        result = code
      } catch {
        if admitted && !Task.isCancelled { failed = true }
      }
    }
  }

  private func clear() {
    closed = true
    operation?.cancel()
    operation = nil
    result = nil
  }

  private func close() {
    guard !closed else { return }
    clear()
    dismiss()
  }
}

struct ReceiveDraftView: View {
  private enum Source {
    case online(DraftHandoffSelection)
    case saved(SavedDraftHandoff)
  }
  private let source: Source

  init(selection: DraftHandoffSelection) { source = .online(selection) }
  init(saved: SavedDraftHandoff) { source = .saved(saved) }

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @Environment(\.isSceneCaptured) private var captured
  @State private var code = ""
  @State private var operation: Task<Void, Never>?
  @State private var draft: NewTextDraftSession?
  @State private var failed = false
  @State private var closed = false

  private var admitted: Bool {
    guard !closed, phase == .active, !captured else { return false }
    return switch source {
    case .online(let selection): selection.isCurrent(in: store)
    case .saved(let selection): selection.isCurrent(in: store)
    }
  }

  var body: some View {
    NavigationStack {
      if admitted {
        if let draft {
          LocalDraftEditor(session: draft, title: "Continue a draft", close: close)
        } else {
          prompt
        }
      }
    }
    .privacySensitive()
    .interactiveDismissDisabled(operation != nil)
    .onChange(of: admitted, initial: true) { _, allowed in
      if !allowed { close() }
    }
    .onDisappear { clear() }
  }

  private var prompt: some View {
    Form {
      Section {
        Text(
          "Enter the code from your other device. This creates a separate local draft in Personal. No existing files will change."
        )
        SecureField(
          "Draft code",
          text: Binding(
            get: { code },
            set: { value in
              if let input = DraftHandoffCodec.codeFieldInput(value) {
                code = input
                failed = false
              } else {
                failed = true
              }
            })
        )
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .disabled(operation != nil)
        .accessibilityIdentifier("draft-handoff.code")
        .onSubmit(receive)
        if failed {
          Text(
            "Check the code and that this is the original file in Personal for the same account.")
        }
        if operation == nil {
          Button("Open draft", action: receive)
            .disabled(failed || !DraftHandoffCodec.isValidCode(code))
        } else {
          ProgressView()
        }
      }
    }
    .navigationTitle("Continue a draft")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel", role: .cancel, action: close)
      }
    }
  }

  private func receive() {
    guard admitted, operation == nil, draft == nil, !failed, DraftHandoffCodec.isValidCode(code)
    else {
      return
    }
    let submitted = code
    code = ""
    failed = false
    operation = Task { @MainActor in
      defer { operation = nil }
      do {
        let opened: NewTextDraftSession
        switch source {
        case .online(let selection):
          opened = try await store.receiveDraftHandoff(selection, code: submitted)
        case .saved(let selection):
          opened = try await store.receiveSavedDraftHandoff(selection, code: submitted)
        }
        guard admitted, !Task.isCancelled else { return }
        draft = opened
      } catch {
        if admitted && !Task.isCancelled { failed = true }
      }
    }
  }

  private func clear() {
    closed = true
    operation?.cancel()
    operation = nil
    code = ""
    draft = nil
  }

  private func close() {
    guard !closed else { return }
    clear()
    dismiss()
  }
}
