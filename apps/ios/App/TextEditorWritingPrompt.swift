import SwiftUI

extension View {
  func raiunTextEditorSurface(showPrompt: Bool) -> some View {
    modifier(RaiunTextEditorSurface(showPrompt: showPrompt))
  }
}

private struct RaiunTextEditorSurface: ViewModifier {
  @Environment(\.raiunTheme) private var theme
  let showPrompt: Bool

  func body(content: Content) -> some View {
    let outline = RoundedRectangle(cornerRadius: 12)
    return content.scrollContentBackground(.hidden)
      .background(theme.surface, in: outline)
      .overlay {
        outline.strokeBorder(theme.mutedText)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
      .overlay(alignment: .topLeading) {
        if showPrompt {
          Text("Start writing")
            .font(.system(.body, design: .monospaced))
            .foregroundStyle(theme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 5)
            .padding(.top, 8)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
      }
      .accessibilityHint(showPrompt ? Text("Start writing") : Text(""))
  }
}
