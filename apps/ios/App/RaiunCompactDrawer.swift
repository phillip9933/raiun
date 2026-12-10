import Foundation
import RaiunCore
import SwiftUI

struct RaiunDrawerEdgeSwipe: ViewModifier {
  @Environment(\.layoutDirection) private var layoutDirection
  let open: (@MainActor () -> Void)?

  func body(content: Content) -> some View {
    content.overlay(alignment: .leading) {
      if let open {
        Color.clear
          .frame(width: 24)
          .frame(maxHeight: .infinity)
          .contentShape(Rectangle())
          .gesture(
            DragGesture(minimumDistance: 18).onEnded { value in
              let inward =
                layoutDirection == .leftToRight
                ? value.translation.width : -value.translation.width
              if inward >= 56 && inward > abs(value.translation.height) * 1.5 { open() }
            }
          )
          .padding(.top, 64)
          .padding(.bottom, 20)
          .accessibilityHidden(true)
      }
    }
  }
}

struct RaiunCompactDrawer: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.layoutDirection) private var layoutDirection
  @AccessibilityFocusState private var headerFocused: Bool
  let destinations: [CompactTabDestination]
  let selected: CompactTabDestination?
  let finish: RaiunSurfaceFinish
  let select: (CompactTabDestination) -> Void
  let openDeletedFiles: (() -> Void)?
  let openVaults: (() -> Void)?
  let openSettings: () -> Void
  let personalStorage: CloudSpacePresentation?
  let dismiss: () -> Void

  private static let communityURL = URL(string: "https://github.com/orgs/opencloud-eu/discussions")!

  var body: some View {
    GeometryReader { geometry in
      panel
        .frame(width: min(340, geometry.size.width * 0.82))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
  }

  private var panel: some View {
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
    .onAppear { headerFocused = true }
    .simultaneousGesture(
      DragGesture(minimumDistance: 24).onEnded { gesture in
        let inward =
          layoutDirection == .leftToRight
          ? -gesture.translation.width : gesture.translation.width
        if inward >= 56 && inward > abs(gesture.translation.height) * 1.5 { dismiss() }
      })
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
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      drawerLabel(title, image: image)
        .background(selected ? theme.accent.opacity(0.12) : .clear, in: Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func drawerLabel(_ title: LocalizedStringKey, image: String) -> some View {
    HStack(spacing: 12) {
      Image(systemName: image).frame(width: 24).accessibilityHidden(true)
      Text(title).fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 4)
    .frame(minHeight: 48)
    .contentShape(Rectangle())
  }
}
