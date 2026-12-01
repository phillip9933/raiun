#if DEBUG
  import SwiftUI

  // DEV-LIMIT(IOS-005): Native Menu/sheet reference; no account or model work.
  struct MenuSheetProbeView: View {
    private enum Target: Identifiable, Hashable {
      case favorites
      var id: Self { self }
    }
    @State private var selected: Target?

    var body: some View {
      AppNavigation {
        List { Text("Menu reference body").font(.body) }
          .listStyle(.plain)
          .navigationTitle("Personal")
          .toolbar {
            ToolbarItem(placement: .topBarLeading) {
              Button {
              } label: {
                Label("Back", systemImage: "chevron.left")
              }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
              Menu("View and history", systemImage: "ellipsis.circle") {
                Button("Recents", systemImage: "clock") {}
                Button {
                  selected = .favorites
                } label: {
                  Label("Favorites", systemImage: "star")
                }
                .accessibilityIdentifier("files.favorites")
                Button("Grid view", systemImage: "square.grid.2x2") {}
              }
              .accessibilityIdentifier("files.view-history")
              Button("Search account", systemImage: "magnifyingglass") {}
                .accessibilityIdentifier("files.search-account")
              Menu("Add", systemImage: "plus") {
                Button("New folder", systemImage: "folder.badge.plus") {}
                Button("Upload file", systemImage: "arrow.up.doc") {}
              }
              .disabled(true)
              .accessibilityIdentifier("files.add")
            }
          }
          .sheet(item: $selected) { _ in
            NavigationStack {
              List { Text("Menu reference sheet").font(.body) }
                .navigationTitle("Favorites")
                .safeAreaInset(edge: .bottom) {
                  Button {
                    selected = nil
                  } label: {
                    Text("Close").font(.body)
                      .foregroundStyle(Color(uiColor: .systemBackground))
                      .frame(maxWidth: .infinity, minHeight: 48)
                  }
                  .buttonStyle(.borderedProminent)
                  .tint(Color(uiColor: .label))
                  .accessibilityIdentifier("favorites.close")
                  .padding()
                  .background(.bar)
                }
            }
          }
      } offline: {
        Text("Offline reference").font(.body)
      } transfers: {
        Text("Transfers reference").font(.body)
      } settings: {
        Text("Settings reference").font(.body)
      }
    }
  }
#endif
