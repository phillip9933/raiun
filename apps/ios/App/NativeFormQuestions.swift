import Foundation
import RaiunCore
import SwiftUI

struct NativeFormQuestions: View {
  let form: FormPreview
  @State private var query = ""
  @State private var requiredOnly = false
  @FocusState private var searchFocused: Bool

  var body: some View {
    let visible = NativeFormPresentation.visibleIndices(
      in: form, query: query, requiredOnly: requiredOnly)
    let noMatches = !form.fields.isEmpty && visible.isEmpty
    List {
      Section("Form preview") {
        Text("Read-only preview. Use the published form to respond.")
        Text(verbatim: form.title).font(.headline).accessibilityAddTraits(.isHeader)
        if !form.fields.isEmpty {
          searchField
          Toggle("Required only", isOn: $requiredOnly)
          if noMatches { Text("No questions match these filters.") }
        }
        if !form.description.allSatisfy(\.isWhitespace) { Text(verbatim: form.description) }
        if form.fields.isEmpty { Text("This form has no questions.") }
      }
      ForEach(visible, id: \.self) { index in
        question(form.fields[index], number: index + 1)
      }
    }
    .scrollDismissesKeyboard(.interactively)
    .onChange(of: noMatches) { _, empty in
      if empty {
        AccessibilityNotification.Announcement(
          String(localized: "No questions match these filters.")
        ).post()
      }
    }
  }

  private var searchField: some View {
    HStack {
      TextField(
        "Search questions",
        text: Binding(get: { query }, set: { query = NativeFormPresentation.searchInput($0) })
      )
      .focused($searchFocused)
      .accessibilityLabel("Search questions")
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .submitLabel(.search)
      .onSubmit { searchFocused = false }
      if !query.isEmpty {
        Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
          .frame(minWidth: 44, minHeight: 44)
      }
    }
  }

  private func question(_ field: FormPreviewField, number: Int) -> some View {
    let label =
      field.label.allSatisfy(\.isWhitespace) ? String(localized: "Untitled question") : field.label
    return Section {
      Text(verbatim: "\(number.formatted()). " + label)
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if let type = NativeFormPresentation.answerTypeLabel(field.type) {
        Text(LocalizedStringKey(type)).font(.caption)
      }
      if field.required { Text("Required").font(.caption.bold()) }
      if !field.description.allSatisfy(\.isWhitespace) { Text(verbatim: field.description) }
      ForEach(field.options.indices, id: \.self) { option in
        Text(verbatim: "• " + field.options[option])
      }
    }
  }
}
