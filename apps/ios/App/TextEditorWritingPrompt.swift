import SwiftUI

extension View {
  func raiunTextEditorSurface(showPrompt: Bool) -> some View {
    let outline = RoundedRectangle(cornerRadius: 12)
    return scrollContentBackground(.hidden)
      .background(RaiunTheme.surface, in: outline)
      .overlay {
        outline.strokeBorder(RaiunTheme.mutedText)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
      .writingPrompt(visible: showPrompt)
  }

  private func writingPrompt(visible: Bool) -> some View {
    overlay(alignment: .topLeading) {
      if visible {
        Text("Start writing")
          .font(.system(.body, design: .monospaced))
          .foregroundStyle(RaiunTheme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 5)
          .padding(.top, 8)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
    }
    .accessibilityHint(visible ? Text("Start writing") : Text(""))
  }
}
