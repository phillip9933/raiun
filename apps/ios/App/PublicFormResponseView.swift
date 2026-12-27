import Foundation
import RaiunCore
import SwiftUI

struct PublicFormResponseView: View {
  let session: PublicFormResponseSession
  @Binding var deliveryPending: Bool
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @Environment(\.locale) private var locale
  @State private var pasted = ""
  @State private var loaded: Loaded?
  @State private var draft: [String: PublicFormDraftValue] = [:]
  @State private var overLimitFields: Set<String> = []
  @State private var review: [String: PublicFormAnswer]?
  @State private var work: Task<Void, Never>?
  @State private var notice: LocalizedStringKey?
  @State private var finished = false
  @State private var confirmDiscard = false

  private struct Loaded {
    let link: PublicFormResponseSession.Link
    let form: PublicForm
  }

  private var current: Bool { phase == .active && store.contentIsReady && session.isCurrent }
  private var hasUnsubmittedAnswers: Bool { !draft.isEmpty || !overLimitFields.isEmpty }

  var body: some View {
    NavigationStack {
      Form {
        if current {
          if finished {
            status
          } else {
            if let loaded {
              if let review {
                submissionReview(loaded, answers: review)
              } else {
                questions(loaded.form)
              }
            } else {
              linkEntry
            }
          }
        }
      }
      .navigationTitle("Answer a form")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close", action: requestClose).disabled(work != nil && review != nil)
        }
      }
    }
    .interactiveDismissDisabled(hasUnsubmittedAnswers || (work != nil && review != nil))
    .alert("Discard answers?", isPresented: $confirmDiscard) {
      Button("Discard answers", role: .destructive, action: close)
      Button("Keep editing", role: .cancel) {}
    }
    .privacySensitive()
    .onChange(of: current, initial: true) { _, current in
      if !current { close() }
    }
    .onReceive(store.appLock.objectWillChange) { _ in
      if !current { close() }
    }
    .onDisappear { clear() }
  }

  private var linkEntry: some View {
    Section {
      Text("Paste a public form link from your current server.")
      Text("Forms with attachments or a sign-in requirement aren’t supported here.")
        .foregroundStyle(.secondary)
      SecureField("Public form link", text: linkInput)
        .keyboardType(.URL)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .disabled(work != nil)
      if work != nil {
        ProgressView("Loading form…")
      } else {
        Button("Load form", action: load)
          .disabled(pasted.isEmpty)
      }
      status
    }
  }

  private var linkInput: Binding<String> {
    Binding {
      pasted
    } set: { value in
      if value.utf8.count <= 4_608 {
        pasted = value
        notice = nil
      } else {
        pasted = ""
        notice = "Enter a valid public form link from this server."
      }
    }
  }

  @ViewBuilder
  private var status: some View {
    if let notice { Text(notice).accessibilityIdentifier("public-form.status") }
  }

  private func questions(_ form: PublicForm) -> some View {
    Group {
      formHeader(form)
      Text("Answers stay in memory and are lost when you leave.")
        .foregroundStyle(.secondary)
      ForEach(form.fields, id: \.id) { field in
        PublicFormQuestionView(
          field: field,
          draft: Binding {
            draft[field.id]
          } set: {
            draft[field.id] = $0
          }, tooLong: answerTooLong(field.id))
      }
      Section {
        Button("Review answers") { prepareReview(form) }
          .disabled(!overLimitFields.isEmpty)
        if overLimitFields.isEmpty {
          status
        } else {
          Text("Check the required answers, formats and limits before continuing.")
        }
      }
    }
  }

  private func answerTooLong(_ id: String) -> Binding<Bool> {
    Binding {
      overLimitFields.contains(id)
    } set: { exceedsLimit in
      if exceedsLimit { overLimitFields.insert(id) } else { overLimitFields.remove(id) }
    }
  }

  private func formHeader(_ form: PublicForm) -> some View {
    Section {
      Text(verbatim: form.title).font(.headline)
      if !form.description.isEmpty { Text(verbatim: form.description) }
    }
  }

  private func submissionReview(_ loaded: Loaded, answers: [String: PublicFormAnswer]) -> some View
  {
    Group {
      formHeader(loaded.form)
      Section("Review answers") {
        if answers.isEmpty { Text("No answers entered.") }
        ForEach(loaded.form.fields, id: \.id) { field in
          if let answer = answers[field.id] {
            VStack(alignment: .leading, spacing: 4) {
              Text(verbatim: field.label).font(.headline)
              PublicFormAnswerValue(answer: answer, field: field)
            }
          }
        }
      }
      Section {
        LabeledContent("Server") { Text(verbatim: loaded.link.origin.absoluteString) }
        Text(
          "Your answers are sent without your Raiun sign-in. The form owner can see what you send."
        )
        if work != nil {
          ProgressView("Sending response…")
        } else {
          Button("Send response") { send(loaded, answers: answers) }
          Button("Edit answers") { review = nil }
        }
      } footer: {
        Text("If sending is interrupted, check with the form owner before trying again.")
      }
    }
  }

  private func load() {
    guard current, work == nil, loaded == nil, !finished else { return }
    let link: PublicFormResponseSession.Link
    do {
      link = try session.link(from: pasted)
    } catch {
      notice = "Enter a valid public form link from this server."
      return
    }
    pasted = ""
    notice = nil
    work = Task {
      defer { work = nil }
      do {
        let form = try await session.load(link)
        guard !Task.isCancelled, current else { return }
        loaded = Loaded(link: link, form: form)
      } catch {
        guard !Task.isCancelled, current else { return }
        notice = responseMessage(error)
      }
    }
  }

  private func prepareReview(_ form: PublicForm) {
    guard current, work == nil, review == nil, !finished, overLimitFields.isEmpty else { return }
    do {
      var answers: [String: PublicFormAnswer] = [:]
      for field in form.fields {
        answers[field.id] = try draft[field.id]?.answer(for: field, locale: locale)
      }
      review = try form.validate(answers)
      notice = nil
    } catch {
      notice = "Check the required answers, formats and limits before continuing."
    }
  }

  private func send(_ loaded: Loaded, answers: [String: PublicFormAnswer]) {
    guard current, work == nil, review != nil, !finished else { return }
    notice = nil
    // Leave only a warning flag in the parent if scene loss clears this draft mid-send.
    deliveryPending = true
    work = Task {
      defer { work = nil }
      let message: LocalizedStringKey
      do {
        let result = try await session.submit(answers, for: loaded.form, at: loaded.link)
        switch result {
        case .submitted: message = "Response sent."
        case .duplicate: message = "The server already recorded this response."
        }
      } catch {
        message = responseMessage(error)
      }
      guard current, !Task.isCancelled else { return }
      deliveryPending = false
      self.loaded = nil
      draft.removeAll()
      review = nil
      finished = true
      notice = message
    }
  }

  private func responseMessage(_ error: any Error) -> LocalizedStringKey {
    switch error as? PublicFormsError {
    case .invalidLink?: return "Enter a valid public form link from this server."
    case .invalidAnswers?:
      return "Check the required answers, formats and limits before continuing."
    case .unsupportedForm?: return "Raiun can’t answer this form. Ask its owner for another way."
    case .changed?: return "The form changed. Open it again to review the latest version."
    case .rejected?: return "The server rejected this response. Check with the form owner."
    case .uncertain?:
      return "Raiun couldn’t confirm delivery. Check with the form owner before trying again."
    default:
      return "Couldn’t open this form. Check the link and whether it’s still accepting answers."
    }
  }

  private func close() {
    clear()
    dismiss()
  }

  private func requestClose() {
    if current, hasUnsubmittedAnswers {
      confirmDiscard = true
    } else {
      close()
    }
  }

  private func clear() {
    session.invalidate()
    confirmDiscard = false
    work?.cancel()
    work = nil
    pasted = ""
    loaded = nil
    draft.removeAll()
    overLimitFields.removeAll()
    review = nil
    notice = nil
  }
}
