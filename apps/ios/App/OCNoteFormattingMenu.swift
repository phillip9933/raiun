import SwiftUI

struct OCNoteFormattingMenu: View {
  let format: @MainActor (OCNoteFormattingCommand) -> Void

  var body: some View {
    Menu("Formatting") {
      Button("Bold") { format(.bold) }
      Button("Italic") { format(.italic) }
      Button("Underline") { format(.underline) }
      Button("Strikethrough") { format(.strike) }
      Divider()
      Button("Heading") { format(.heading) }
      Button("Bulleted list") { format(.bullets) }
      Button("Numbered list") { format(.numbered) }
      Button("Checklist") { format(.tasks) }
      Button("Quote") { format(.quote) }
      Divider()
      Button("Undo") { format(.undo) }
      Button("Redo") { format(.redo) }
    }
  }
}
