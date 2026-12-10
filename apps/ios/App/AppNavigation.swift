import SwiftUI
import UIKit

/// Keeps compact navigation native while giving regular-width iPads scaling sidebar rows.
struct AppNavigation<
  FilesContent: View, OfflineContent: View, TransfersContent: View, SettingsContent: View
>: View {
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @AppStorage(CompactTabOrder.storageKey) private var compactTabOrder = CompactTabOrder.defaultValue
  @State private var selection: Destination? = .files
  @State private var columnVisibility = NavigationSplitViewVisibility.all
  private let filesRequest: UUID?
  private let admittedScene: (@MainActor () -> UUID?)?
  private let files: FilesContent
  private let offline: OfflineContent
  private let transfers: TransfersContent
  private let settings: SettingsContent

  private typealias Destination = CompactTabDestination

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
        ForEach(CompactTabOrder.destinations(from: compactTabOrder), id: \.self) { destination in
          compactTab(destination)
            .tag(Optional(destination))
            .tabItem { Label(destination.title, systemImage: destination.systemImage) }
        }
      }
    }
  }

  @ViewBuilder private func compactTab(_ destination: Destination) -> some View {
    switch destination {
    case .files: NavigationStack { filesContent }
    case .offline: NavigationStack { offline }
    case .transfers: NavigationStack { transfers }
    case .settings:
      NavigationStack { settings }
        .modifier(SettingsTabBarBackground(largeText: dynamicTypeSize.isAccessibilitySize))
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
  let openTransfers: @MainActor () -> Void

  private struct Owner: Hashable {
    let scene: UUID
    let accountID: Data
    let transferID: Data
  }

  var body: some View {
    if scenePhase == .active, let scene = admittedScene(), store.contentIsReady,
      !store.recoveryRequired, !store.recoveryInProgress,
      let accountID = store.selectedAccount?.id
    {
      let active = library.transfers.filter { isActive($0, for: accountID) }
      if let first = active.first {
        let generation = store.contextGeneration
        let owner = Owner(
          scene: scene, accountID: Data(accountID.utf8), transferID: Data(first.id.utf8))
        let detail = active.count == 1 ? activity(first) : ("Transfers in progress", nil)
        ActiveTransferSummaryCard(
          title: detail.0, fraction: detail.1,
          canInteract: {
            guard scenePhase == .active, admittedScene() == scene, store.contentIsReady,
              !store.recoveryRequired, !store.recoveryInProgress,
              store.contextGeneration == generation, let currentAccount = store.selectedAccount,
              currentAccount.id.utf8.elementsEqual(accountID.utf8),
              let current = library.transfers.first(where: { isActive($0, for: accountID) })
            else { return false }
            return current.id.utf8.elementsEqual(first.id.utf8)
          },
          openTransfers: openTransfers
        )
        .id(owner)
      }
    }
  }

  private func isActive(_ entry: TransferEntry, for accountID: String) -> Bool {
    entry.accountID.utf8.elementsEqual(accountID.utf8) && entry.status.isActive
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
    let received = min(max(bytes, 0), total)
    let value = Double(received) / Double(total)
    return received < total ? min(value, Double(1).nextDown) : value
  }
}

private struct ActiveTransferSummaryCard: View {
  @State private var expanded = false
  let title: LocalizedStringKey
  let fraction: Double?
  let canInteract: @MainActor () -> Bool
  let openTransfers: @MainActor () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Button {
        guard canInteract() else { return }
        expanded.toggle()
      } label: {
        header
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text(title))
      .accessibilityValue(progressText ?? Text(""))
      .accessibilityHint(expanded ? Text("Hide transfer details") : Text("Show transfer details"))
      .accessibilityIdentifier("files.active-transfer-summary")

      if expanded {
        Divider().padding(.horizontal, 12)
        Button {
          guard canInteract() else { return }
          openTransfers()
        } label: {
          Text("Open Transfers")
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(RaiunTheme.accent)
        .padding(.horizontal, 12)
        .accessibilityIdentifier("files.open-transfers")
      }
    }
    .background(RaiunTheme.surface, in: RoundedRectangle(cornerRadius: 12))
    .overlay {
      RoundedRectangle(cornerRadius: 12)
        .strokeBorder(RaiunTheme.divider)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    .frame(maxWidth: 460)
    .padding(.horizontal, 12)
    .padding(.vertical, 4)
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 12) {
        Image(systemName: "arrow.up.arrow.down")
          .foregroundStyle(RaiunTheme.accent)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(title).font(.subheadline.weight(.semibold))
          if let progressText {
            progressText
              .font(.subheadline.monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }
        .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Image(systemName: expanded ? "chevron.up" : "chevron.down")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      if let fraction {
        ProgressView(value: fraction)
          .progressViewStyle(.linear)
          .tint(RaiunTheme.accent)
          .accessibilityHidden(true)
      }
    }
    .foregroundStyle(.primary)
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .frame(minHeight: 44)
    .contentShape(Rectangle())
  }

  private var progressText: Text? {
    fraction.map {
      Text($0, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
    }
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
