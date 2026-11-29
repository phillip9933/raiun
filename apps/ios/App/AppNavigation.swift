import SwiftUI
import UIKit

/// Keeps compact navigation native while giving regular-width iPads scaling sidebar rows.
struct AppNavigation<
  FilesContent: View, OfflineContent: View, TransfersContent: View, SettingsContent: View
>: View {
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @State private var selection: Destination? = .files
  @State private var columnVisibility = NavigationSplitViewVisibility.all
  private let files: FilesContent
  private let offline: OfflineContent
  private let transfers: TransfersContent
  private let settings: SettingsContent

  private enum Destination: Hashable {
    case files, offline, transfers, settings
  }

  init(
    @ViewBuilder files: () -> FilesContent,
    @ViewBuilder offline: () -> OfflineContent,
    @ViewBuilder transfers: () -> TransfersContent,
    @ViewBuilder settings: () -> SettingsContent
  ) {
    self.files = files()
    self.offline = offline()
    self.transfers = transfers()
    self.settings = settings()
  }

  var body: some View {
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
      TabView {
        NavigationStack { files }
          .tabItem { Label("Files", systemImage: "folder") }
        NavigationStack { offline }
          .tabItem { Label("Offline", systemImage: "arrow.down.circle") }
        NavigationStack { transfers }
          .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
        NavigationStack { settings }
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
