import RaiunCore
import SwiftUI

struct ExistingTextDraftComparisonView: View {
  let cloud: String
  let draft: String
  let difference: ExistingEditorComparison.Result
  var encodingChanged = false

  @State private var selected: Version = .changes

  private enum Version: Hashable {
    case changes, draft, cloud
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Picker("Compare versions", selection: $selected) {
        Text("Changes").tag(Version.changes)
        Text("My draft").tag(Version.draft)
        Text("Cloud file").tag(Version.cloud)
      }
      .pickerStyle(.menu)
      if selected == .changes {
        if encodingChanged {
          Text("The files use different UTF-8 byte order marks.")
            .font(.footnote)
        }
        if difference.limited {
          Text("There are too many changed lines to compare here. Open either version to read it.")
        } else if difference.lines.isEmpty {
          Text("The text is identical.")
        } else {
          ForEach(Array(difference.lines.enumerated()), id: \.offset) { _, line in
            VStack(alignment: .leading, spacing: 4) {
              if line.change == .removed {
                Text("Cloud line \(line.number)").font(.caption).foregroundStyle(.secondary)
              } else {
                Text("Draft line \(line.number)").font(.caption).foregroundStyle(.secondary)
              }
              Text(verbatim: line.text).font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
            }
          }
        }
      } else {
        Text(verbatim: selected == .cloud ? cloud : draft)
          .font(.system(.body, design: .monospaced))
          .textSelection(.enabled)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .privacySensitive()
  }
}
