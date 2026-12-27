import SwiftUI

/// A transient, read-only line view. Never add line numbers to the document.
struct DocumentSourceNavigator: View {
  @State private var index: DocumentSourceIndex
  let markdown: Bool
  let apply: (_ original: String, _ text: String, _ selection: Range<Int>) -> Bool
  init(source: String, markdown: Bool, apply: @escaping (String, String, Range<Int>) -> Bool) {
    _index = State(initialValue: DocumentSourceIndex(source))
    self.markdown = markdown
    self.apply = apply
  }
  @Environment(\.dismiss) private var dismiss
  @State private var needle = ""
  @State private var replacement = ""
  @State private var matches: [Range<Int>] = []
  @State private var position = 0
  @State private var number = ""
  @State private var rejected = false
  @State private var showReplace = false
  @State private var wrap = true
  @State private var numbered = true

  var body: some View {
    NavigationStack {
      List {
        Section {
          TextField("Find in text", text: $needle)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .onChange(of: needle) { _, input in
              matches = index.matches(input)
              position = 0
              rejected = false
            }
          if matches.indices.contains(position) {
            result(matches[position])
          } else if !needle.isEmpty {
            Text("No matches found")
          }
        }
        if rejected {
          Text("The change could not be applied. Close and check the current document.")
        }
        if needle.isEmpty {
          Section {
            LabeledContent("Words", value: String(index.words))
            LabeledContent("Characters", value: String(index.characters))
            HStack {
              TextField("Go to line", text: $number).keyboardType(.numberPad)
              Button("Go") {
                if let line = lineNumber { selectLine(line) }
              }.disabled(lineNumber == nil)
            }
          }
          if markdown {
            let headings = index.headingIndices()
            if !headings.isEmpty {
              Section("Headings") {
                ForEach(headings, id: \.self) { i in lineButton(i) }
              }
            }
          }
          Section("Line view") {
            Toggle("Line numbers", isOn: $numbered)
            Toggle("Wrap lines", isOn: $wrap)
            ForEach(index.lines.indices, id: \.self) { i in
              if wrap {
                lineButton(i)
              } else {
                ScrollView(.horizontal) { lineButton(i).fixedSize() }
              }
            }
          }
        }
      }
      .navigationTitle("Find and navigate")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
      }
    }
    .privacySensitive()
  }

  private var lineNumber: Int? {
    guard let n = Int(number), n > 0, n <= index.lines.count else { return nil }
    return n - 1
  }

  private func lineButton(_ i: Int) -> some View {
    Button {
      selectLine(i)
    } label: {
      HStack(alignment: .firstTextBaseline) {
        if numbered { Text(verbatim: String(i + 1)).foregroundStyle(.secondary) }
        Text(verbatim: String(index.lines[i])).foregroundStyle(.primary)
      }
      .font(.system(.body, design: .monospaced))
      .frame(minHeight: 44)
    }
  }

  private func selectLine(_ i: Int) {
    let offset = index.offsets[i]
    complete(index.source, offset..<(offset + index.lines[i].count))
  }

  private func complete(_ value: String, _ range: Range<Int>) {
    if apply(index.source, value, range) { dismiss() } else { rejected = true }
  }

  @ViewBuilder private func result(_ match: Range<Int>) -> some View {
    let text = index.source
    let start = text.index(text.startIndex, offsetBy: match.lowerBound)
    let end = text.index(start, offsetBy: match.count)
    let before = String(text[..<start].suffix(40))
    let after = String(text[end...].prefix(40))
    let selected = String(text[start..<end])
    HStack {
      Button {
        position = (position + matches.count - 1) % matches.count
      } label: {
        Image(systemName: "chevron.left").frame(width: 44, height: 44)
      }.accessibilityLabel("Previous match")
      Spacer()
      Text(verbatim: "\(position + 1) / \(matches.count)").monospacedDigit()
      Spacer()
      Button {
        position = (position + 1) % matches.count
      } label: {
        Image(systemName: "chevron.right").frame(width: 44, height: 44)
      }.accessibilityLabel("Next match")
    }.buttonStyle(.borderless)
    Text(
      "\(Text(verbatim: before))\(Text(verbatim: selected).bold().underline())\(Text(verbatim: after))"
    )
    Button("Select match") { complete(text, match) }
    DisclosureGroup("Replace", isExpanded: $showReplace) {
      TextField("Replacement", text: $replacement)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
      LabeledContent("Preview") { Text(verbatim: before + replacement + after) }
      Button("Replace this match") {
        if let edit = index.replacing(match, with: replacement) {
          complete(edit.text, edit.selection)
        }
      }
      .disabled(selected.utf8.elementsEqual(replacement.utf8))
    }
  }
}

extension View {
  func documentSourceLayout(_ text: String) -> some View {
    frame(minHeight: text.count > 400 ? 280 : 180, maxHeight: .infinity, alignment: .topLeading)
  }
}
