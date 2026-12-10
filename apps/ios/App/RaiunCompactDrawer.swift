import RaiunCore
import SwiftUI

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
          Divider().padding(.vertical, 6)
          drawerButton("Settings", image: "gearshape", action: openSettings)
            .accessibilityIdentifier("navigation.settings")
          if let personalStorage,
            personalStorage.usedBytes != nil
              || personalStorage.remainingBytes != nil
          {
            VStack(alignment: .leading, spacing: 4) {
              Text("Personal storage").font(.subheadline)
              SpaceStorageSummary(details: personalStorage)
            }
            .padding(12)
          }
        }
        .padding(8)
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

  private func drawerButton(
    _ title: LocalizedStringKey, image: String, selected: Bool = false,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 12) {
        Image(systemName: image).frame(width: 24).accessibilityHidden(true)
        Text(title).fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 4)
      .frame(minHeight: 48)
      .contentShape(Rectangle())
      .background(selected ? theme.accent.opacity(0.12) : .clear, in: Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}
