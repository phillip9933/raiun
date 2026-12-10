import SwiftUI

extension View {
  func writingPrompt(visible: Bool) -> some View {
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
