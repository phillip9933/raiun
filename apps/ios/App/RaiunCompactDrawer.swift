import Foundation
import RaiunCore
import SwiftUI

struct RaiunCompactDrawer: View {
  @Environment(\.raiunTheme) private var theme
  @AccessibilityFocusState private var headerFocused: Bool
  let destinations: [CompactTabDestination]
  let selected: CompactTabDestination?
  let finish: RaiunSurfaceFinish
  let select: (CompactTabDestination) -> Void
  let openDeletedFiles: (() -> Void)?
  let openVaults: (() -> Void)?
  let openBackups: () -> Void
  let openFileChecks: (() -> Void)?
  let openApps: (() -> Void)?
  let openGallery: () -> Void
  let openSettings: () -> Void
  let personalStorage: CloudSpacePresentation?
  let isOpen: Bool
  let isSliding: Bool
  let mayActivateRow: () -> Bool
  let dismiss: () -> Void

  private static let communityURL = URL(string: "https://github.com/orgs/opencloud-eu/discussions")!

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        RaiunBrand()
          .accessibilityAddTraits(.isHeader)
          .accessibilityFocused($headerFocused)
        Spacer(minLength: 0)
        Button(action: dismiss) {
          Image(systemName: "xmark").frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close menu")
        .accessibilityIdentifier("navigation.drawer.close")
      }
      .padding(.horizontal, 12)
      Divider()
      GeometryReader { viewport in
        ScrollView {
          VStack(alignment: .leading, spacing: 4) {
            ForEach(destinations, id: \.self) { tab in
              drawerButton(tab.title, image: tab.systemImage, selected: selected == tab) {
                select(tab)
              }
              .accessibilityIdentifier("navigation.menu.\(tab.rawValue)")
            }
            drawerButton("Backup & sync", image: "externaldrive", action: openBackups)
              .accessibilityIdentifier("navigation.menu.backups")
            drawerButton("Photo gallery", image: "photo.on.rectangle", action: openGallery)
              .accessibilityIdentifier("navigation.menu.gallery")
            if let openFileChecks {
              drawerButton(
                "File checks", image: "doc.text.magnifyingglass", detail: "Find duplicates",
                action: openFileChecks
              )
              .accessibilityIdentifier("navigation.menu.file-checks")
            }
            if let openApps {
              drawerButton("OpenCloud apps", image: "square.grid.2x2", action: openApps)
                .accessibilityIdentifier("navigation.menu.apps")
            }
            if let openDeletedFiles {
              drawerButton("Deleted files", image: "trash", action: openDeletedFiles)
                .accessibilityIdentifier("navigation.menu.deleted-files")
            }
            if let openVaults {
              drawerButton("Vaults", image: "lock", action: openVaults)
                .accessibilityIdentifier("navigation.menu.vaults")
            }
            Spacer(minLength: 12)
            footer
          }
          .frame(minHeight: max(0, viewport.size.height - 16))
          .padding(8)
          // A moving row can remain under the finger for the entire close
          // gesture. Cancel its press without disabling the outer drag.
          .disabled(isSliding || !isOpen)
        }
        .accessibilityIdentifier("navigation.drawer.items")
      }
    }
    .frame(maxHeight: .infinity)
    .background {
      RaiunChromeBackground(finish: finish).ignoresSafeArea(edges: [.vertical, .leading])
    }
    .overlay(alignment: .trailing) {
      Rectangle().fill(theme.divider).frame(width: 1)
        .allowsHitTesting(false).accessibilityHidden(true)
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("navigation.drawer")
    .accessibilityAction(.escape) { dismiss() }
    .onChange(of: isOpen, initial: true) { _, open in headerFocused = open }
  }

  private var footer: some View {
    VStack(alignment: .leading, spacing: 4) {
      Divider().padding(.vertical, 6)
      drawerButton("Settings", image: "gearshape", action: openSettings)
        .accessibilityIdentifier("navigation.settings")
      Link(destination: Self.communityURL) {
        drawerLabel("Community discussions", image: "bubble.left.and.bubble.right")
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("navigation.community")
      VStack(alignment: .leading, spacing: 4) {
        Text("Personal storage").font(.subheadline.weight(.semibold))
        if let personalStorage,
          personalStorage.usedBytes != nil
            || personalStorage.remainingBytes != nil
        {
          SpaceStorageSummary(details: personalStorage)
        } else {
          Text("Usage unavailable").font(.caption).foregroundStyle(theme.mutedText)
        }
      }
      .padding(12)
      if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
        as? String
      {
        Text("Version \(version)").font(.caption).foregroundStyle(theme.mutedText)
          .padding(.horizontal, 12).padding(.bottom, 8)
      }
    }
  }

  private func drawerButton(
    _ title: LocalizedStringKey, image: String, selected: Bool = false,
    detail: LocalizedStringKey? = nil,
    action: @escaping () -> Void
  ) -> some View {
    Button {
      // The drag can finish before SwiftUI delivers the button action.
      guard mayActivateRow() else { return }
      action()
    } label: {
      drawerLabel(title, image: image, detail: detail)
        .background(selected ? theme.accent.opacity(0.12) : .clear, in: Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func drawerLabel(
    _ title: LocalizedStringKey, image: String, detail: LocalizedStringKey? = nil
  ) -> some View {
    HStack(spacing: 12) {
      Image(systemName: image).frame(width: 24).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).fixedSize(horizontal: false, vertical: true)
        if let detail { Text(detail).font(.caption).foregroundStyle(theme.mutedText) }
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 4)
    .frame(minHeight: 48)
    .contentShape(Rectangle())
  }
}
