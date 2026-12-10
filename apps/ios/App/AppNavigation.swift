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
  private let admittedScene: (@MainActor () -> UUID?)?
  private let files: FilesContent
  private let offline: OfflineContent
  private let transfers: TransfersContent
  private let settings: SettingsContent

  private enum Destination: Hashable {
    case files, offline, transfers, settings
  }

  init(
    filesRequest: UUID? = nil,
    admittedScene: (@MainActor () -> UUID?)? = nil,
    @ViewBuilder files: () -> FilesContent,
    @ViewBuilder offline: () -> OfflineContent,
    @ViewBuilder transfers: () -> TransfersContent,
    @ViewBuilder settings: () -> SettingsContent
  ) {
    self.filesRequest = filesRequest
    self.admittedScene = admittedScene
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
        NavigationStack { filesContent }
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
    case .files: filesContent
    case .offline: offline
    case .transfers: transfers
    case .settings: settings
    }
  }

  private var filesContent: some View {
    files.safeAreaInset(edge: .bottom, spacing: 0) {
      if selection == .files, let admittedScene {
        ActiveTransferSummary(admittedScene: admittedScene) { selection = .transfers }
      }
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

/// Shows current-account activity without moving transfer controls into Files.
private struct ActiveTransferSummary: View {
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary

  let admittedScene: @MainActor () -> UUID?
  let openTransfers: () -> Void

  var body: some View {
    if scenePhase == .active, let scene = admittedScene(), store.contentIsReady,
      !store.recoveryRequired, !store.recoveryInProgress,
      let accountID = store.selectedAccount?.id
    {
      let active = library.transfers.filter {
        $0.accountID.utf8.elementsEqual(accountID.utf8) && $0.status.isActive
      }
      if let first = active.first {
        let generation = store.contextGeneration
        let detail = active.count == 1 ? activity(first) : ("Transfers in progress", nil)
        Button {
          guard scenePhase == .active, admittedScene() == scene, store.contentIsReady,
            !store.recoveryRequired, !store.recoveryInProgress,
            store.contextGeneration == generation, let currentAccount = store.selectedAccount,
            currentAccount.id.utf8.elementsEqual(accountID.utf8)
          else { return }
          openTransfers()
        } label: {
          HStack(spacing: 12) {
            Image(systemName: "arrow.up.arrow.down")
              .foregroundStyle(RaiunTheme.accent)
              .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
              Text(detail.0).font(.subheadline.weight(.semibold))
              if let fraction = detail.1 {
                Text(fraction, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
                  .font(.subheadline.monospacedDigit())
                  .foregroundStyle(.secondary)
              }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward")
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
          }
          .foregroundStyle(.primary)
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
          .frame(minHeight: 44)
          .background(RaiunTheme.surface, in: RoundedRectangle(cornerRadius: 12))
          .overlay {
            RoundedRectangle(cornerRadius: 12)
              .strokeBorder(RaiunTheme.divider)
              .allowsHitTesting(false)
          }
          .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens Transfers")
        .accessibilityIdentifier("files.active-transfer-summary")
        .frame(maxWidth: 460)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
      }
    }
  }

  private func activity(_ entry: TransferEntry) -> (LocalizedStringKey, Double?) {
    switch entry.status {
    case .preparing:
      return ("Preparing upload", fraction(entry.received, of: entry.totalBytes))
    case .uploading:
      if let progress = library.uploadProgress[entry.id] {
        if progress.total > 0, progress.sent >= progress.total {
          return ("Waiting for server confirmation", nil)
        }
        return ("Uploading", fraction(progress.sent, of: progress.total))
      }
      return ("Uploading", nil)
    case .downloading:
      return ("Downloading", fraction(entry.received, of: entry.item.size))
    case .completed, .alreadyPresent, .failed, .cancelled, .interrupted:
      return ("Transfers in progress", nil)
    }
  }

  private func fraction(_ bytes: Int64, of total: Int64?) -> Double? {
    guard let total, total > 0 else { return nil }
    return Double(min(max(bytes, 0), total)) / Double(total)
  }
}

private struct SettingsTabBarBackground: ViewModifier {
  let largeText: Bool

  @ViewBuilder
  func body(content: Content) -> some View {
    #if compiler(>=6.2)
      if #available(iOS 26, *), largeText {
        content
          .toolbarBackground(RaiunTheme.surface, for: .tabBar)
          .toolbarBackgroundVisibility(.visible, for: .tabBar)
      } else {
        content
      }
    #else
      content
    #endif
  }
}
