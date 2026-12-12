import Foundation
import SwiftUI

struct BrowserToolbarScope: Equatable {
  let generation: UUID
  let accessEpoch: UUID
  let scene: AppLockSceneState.ID?
  let sceneRevision: UUID?
  let account: Data
  let server: Data
  let space: Data?
  let spaceRoot: Data?
  let spaceRootID: Data?
  let folder: Data?
  let folderID: Data?
}

struct BrowserToolbarPresentation: Equatable {
  enum Kind: Equatable {
    case history, add, sort

    var title: LocalizedStringKey {
      switch self {
      case .history: "View and history"
      case .add: "Add"
      case .sort: "Sort"
      }
    }

    var identifier: String {
      switch self {
      case .history: "files.view-history"
      case .add: "files.add"
      case .sort: "files.folder-sort"
      }
    }

    var panelID: String { identifier + ".actions" }
    var closeID: String { identifier + ".close" }
  }

  let kind: Kind
  let scope: BrowserToolbarScope
}

struct BrowserToolbarButtonStyle: ButtonStyle {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .contentShape(Rectangle())
      .foregroundStyle(isEnabled ? theme.accent : theme.mutedText)
      .opacity(configuration.isPressed ? 0.6 : 1)
  }
}

/// Persistent browse actions stay reachable while the inline action panel is open.
struct BrowserBrowseToolbar<LocationControl: View, SortControl: View>: View {
  let compact: Bool
  let hasFolder: Bool
  let showsAdd: Bool
  let layout: BrowserFileLayout
  let showsPhotoTimeline: Bool
  let historySelected: Bool
  let addSelected: Bool
  let historyEnabled: Bool
  let addEnabled: Bool
  let openHistory: @MainActor () -> Void
  let openAdd: @MainActor () -> Void
  let openParent: (@MainActor () -> Void)?
  let openAccountSearch: (@MainActor () -> Void)?
  let toggleLayout: @MainActor () -> Void
  @ViewBuilder let locationControl: () -> LocationControl
  @ViewBuilder let sortControl: () -> SortControl

  var body: some View {
    HStack(spacing: 8) {
      locationControl()
      if let openParent {
        control("Up one folder", systemImage: "arrow.left", action: openParent)
          .disabled(!historyEnabled)
          .accessibilityIdentifier("files.folder-up")
      }
      sortControl()
        .font(.callout)
        .labelStyle(.titleAndIcon)
        .frame(maxWidth: .infinity, alignment: .leading)
      if let openAccountSearch {
        control("Search account", systemImage: "magnifyingglass.circle", action: openAccountSearch)
          .disabled(!historyEnabled)
          .accessibilityIdentifier("files.search-account")
      }
      if hasFolder {
        control(
          showsPhotoTimeline ? "Show files" : layout.next.title,
          systemImage: showsPhotoTimeline ? layout.image : layout.next.image, action: toggleLayout
        )
        .disabled(!historyEnabled)
        .accessibilityValue(Text(showsPhotoTimeline ? "Photo timeline" : layout.title))
        .accessibilityIdentifier("files.view-toggle")
      }
      control("View and history", systemImage: "ellipsis.circle", action: openHistory)
        .disabled(!historyEnabled)
        .accessibilityAddTraits(historySelected ? .isSelected : [])
        .accessibilityIdentifier("files.view-history")
      if showsAdd {
        control("Add", systemImage: "plus", action: openAdd)
          .disabled(!addEnabled)
          .accessibilityAddTraits(addSelected ? .isSelected : [])
          .accessibilityIdentifier("files.add")
      }
    }
    .buttonStyle(.borderless)
    .labelStyle(.iconOnly)
    .font(.system(size: 20))
    .padding(.horizontal, 16)
    .padding(.vertical, compact ? 0 : 4)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("files.browse-toolbar")
  }

  private func control(
    _ title: LocalizedStringKey, systemImage: String, action: @escaping @MainActor () -> Void
  ) -> some View {
    Button(action: action) {
      Label(title, systemImage: systemImage)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
  }
}
