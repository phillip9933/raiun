#if RAIUN_VAULT_LINKED
  import SwiftUI

  /// The reader and editor both parse only the displayed page. No source is
  /// placed in scene storage and no page is used as input to a save.
  struct VaultMarkdownPreview: View {
    let pages: [String]
    let identifier: String
    @State private var page = 0
    @State private var blocks: [MarkdownPreviewBlock] = []

    var body: some View {
      VStack(alignment: .leading, spacing: 8) {
        if pages.count > 1 {
          HStack {
            Button {
              show(page - 1)
            } label: {
              Image(systemName: "chevron.left")
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Previous page")
            .accessibilityIdentifier(identifier + ".previous")
            .disabled(page == 0)
            Spacer(minLength: 4)
            Text("Page \(page + 1) of \(pages.count)")
              .font(.footnote.monospacedDigit())
              .multilineTextAlignment(.center)
              .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
              show(page + 1)
            } label: {
              Image(systemName: "chevron.right")
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Next page")
            .accessibilityIdentifier(identifier + ".next")
            .disabled(page + 1 >= pages.count)
          }
          .buttonStyle(.borderless)
          Text("Formatting can differ across page boundaries.")
            .font(.footnote).foregroundStyle(.secondary)
        }
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 8) {
            MarkdownEditorPreview(blocks: blocks)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(page)
        .accessibilityIdentifier(identifier)
      }
      .privacySensitive()
      .onAppear { show(0) }
      .onDisappear {
        blocks = []
        page = 0
      }
    }

    private func show(_ index: Int) {
      guard pages.indices.contains(index) else { return }
      blocks = MarkdownPreviewBlock.render(pages[index])
      page = index
    }
  }
#endif
