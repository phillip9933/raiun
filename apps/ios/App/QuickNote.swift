import RaiunCore
import SwiftUI

struct QuickNotePresentation: Identifiable {
  let id = UUID()
  let session: NewTextDraftSession
}

struct QuickNoteFormat: View {
  @AppStorage private var selection: NewTextDraftKind

  init(preference: String) {
    _selection = AppStorage(wrappedValue: .markdown, preference)
  }

  var body: some View {
    Picker("Quick note format", selection: $selection) {
      Text("Plain text").tag(NewTextDraftKind.plainText)
      Text("Markdown").tag(NewTextDraftKind.markdown)
      Text("OpenCloud note").tag(NewTextDraftKind.openCloudNote)
    }
  }
}
