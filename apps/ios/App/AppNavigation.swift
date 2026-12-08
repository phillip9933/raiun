import SwiftUI
import UIKit

/// Keeps compact navigation native while giving regular-width iPads scaling sidebar rows.
struct AppNavigation<
  FilesContent: View, OfflineContent: View, TransfersContent: View, SettingsContent: View
>: View {
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @State private var selection: Destination? = .files
  @State private var columnVisibility = NavigationSplitViewVisibility.all
  private let filesRequest: UUID?
  private let files: FilesContent
  private let offline: OfflineContent
  private let transfers: TransfersContent
  private let settings: SettingsContent

  private enum Destination: Hashable {
    case files, offline, transfers, settings
  }

  init(
    filesRequest: UUID? = nil,
    @ViewBuilder files: () -> FilesContent,
    @ViewBuilder offline: () -> OfflineContent,
    @ViewBuilder transfers: () -> TransfersContent,
    @ViewBuilder settings: () -> SettingsContent
  ) {
    self.filesRequest = filesRequest
    self.files = files()
    self.offline = offline()
    self.transfers = transfers()
    self.settings = settings()
  }

  var body: some View {
    navigation
      .onChange(of: filesRequest) { _, _ in selection = .files }
  }

  @ViewBuilder private var navigation: some View {
    if UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular {
      NavigationSplitView(columnVisibility: $columnVisibility) {
        List(selection: $selection) {
          NavigationLink(value: Destination.files) {
            sidebarLabel("Files", systemImage: "folder")
          }
          .accessibilityIdentifier("navigation.files")
          NavigationLink(value: Destination.offline) {
            sidebarLabel("Offline", systemImage: "arrow.down.circle")
          }
          .accessibilityIdentifier("navigation.offline")
          NavigationLink(value: Destination.transfers) {
            sidebarLabel("Transfers", systemImage: "arrow.up.arrow.down")
          }
          .accessibilityIdentifier("navigation.transfers")
          NavigationLink(value: Destination.settings) {
            sidebarLabel("Settings", systemImage: "gearshape")
          }
          .accessibilityIdentifier("navigation.settings")
        }
        .listStyle(.sidebar)
        .navigationTitle("Raiun")
      } detail: {
        NavigationStack { selectedContent }
          .id(selection ?? .files)
      }
      .navigationSplitViewStyle(.balanced)
    } else {
      TabView(selection: $selection) {
        NavigationStack { files }
          .tag(Optional(Destination.files))
          .tabItem { Label("Files", systemImage: "folder") }
        NavigationStack { offline }
          .tag(Optional(Destination.offline))
          .tabItem { Label("Offline", systemImage: "arrow.down.circle") }
        NavigationStack { transfers }
          .tag(Optional(Destination.transfers))
          .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
        NavigationStack { settings }
          .modifier(SettingsTabBarBackground(largeText: dynamicTypeSize.isAccessibilitySize))
          .tag(Optional(Destination.settings))
          .tabItem { Label("Settings", systemImage: "gearshape") }
      }
    }
  }

  @ViewBuilder private var selectedContent: some View {
    switch selection ?? .files {
    case .files: files
    case .offline: offline
    case .transfers: transfers
    case .settings: settings
    }
  }

  private func sidebarLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
    HStack {
      // The text names the navigation action; the icon adds no separate spoken content.
      Image(systemName: systemImage).accessibilityHidden(true)
      Text(title)
        .font(.body)
        .fixedSize(horizontal: false, vertical: true)
    }
    .font(.body)
  }
}

private struct SettingsTabBarBackground: ViewModifier {
  let largeText: Bool

  private var backgroundStyle: AnyShapeStyle {
    largeText
      ? AnyShapeStyle(Color(uiColor: .systemBackground)) : AnyShapeStyle(Material.bar)
  }

  @ViewBuilder
  func body(content: Content) -> some View {
    #if compiler(>=6.2)
      if #available(iOS 26, *) {
        // Keep the Settings navigation stack mounted when the system changes text size.
        // Replacing the stack can reset the Form's scroll position.
        content
          .scrollEdgeEffectStyle(largeText ? .hard : .automatic, for: .bottom)
          .toolbarBackground(backgroundStyle, for: .tabBar)
          .toolbarBackgroundVisibility(largeText ? .visible : .automatic, for: .tabBar)
      } else {
        content
      }
    #else
      content
    #endif
  }
}
