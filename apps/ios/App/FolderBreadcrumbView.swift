import SwiftUI

struct FolderBreadcrumbView: View {
  @Environment(\.raiunTheme) private var theme
  let names: [String]
  let jump: @MainActor (Int) -> Void

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView(.horizontal) {
        HStack(spacing: 4) {
          ForEach(names.indices, id: \.self) { index in
            HStack(spacing: 4) {
              if index > 0 {
                Image(systemName: "chevron.forward")
                  .font(.caption)
                  .foregroundStyle(theme.mutedText)
                  .accessibilityHidden(true)
              }
              if index == names.count - 1 {
                nameLabel(at: index)
                  .fontWeight(.semibold)
                  .accessibilityIdentifier("files.breadcrumb.current")
              } else {
                Button {
                  jump(index)
                } label: {
                  nameLabel(at: index)
                    .foregroundStyle(theme.accent)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("files.breadcrumb.\(index)")
              }
            }
            .id(index)
          }
        }
        .padding(.horizontal)
      }
      .scrollIndicators(.hidden)
      .onChange(of: names, initial: true) { _, path in
        proxy.scrollTo(path.count - 1, anchor: .trailing)
      }
    }
  }

  private func nameLabel(at index: Int) -> some View {
    Text(verbatim: names[index])
      .font(.callout)
      .lineLimit(2)
      .padding(.horizontal, 4)
      .frame(maxWidth: 208)
      .fixedSize(horizontal: false, vertical: true)
  }
}
