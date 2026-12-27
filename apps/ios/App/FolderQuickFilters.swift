import Foundation
import RaiunCore
import SwiftUI

struct FolderQuickFilterScope: Hashable {
  let accessEpoch: UUID
  let accountID: String
  let spaceID: String
  let folder: Data
}

struct ScopedFolderQuickFilter {
  let scope: FolderQuickFilterScope
  let selection: FolderQuickFilter
}

struct FolderQuickFilter: Equatable, Sendable {
  enum Modified: CaseIterable, Hashable, Sendable {
    case week, month

    var interval: TimeInterval {
      switch self {
      case .week: 7 * 86_400
      case .month: 30 * 86_400
      }
    }

    var label: LocalizedStringKey {
      switch self {
      case .week: "Past 7 days"
      case .month: "Past 30 days"
      }
    }
  }

  var type: FolderFileKind?
  var modified: Modified?
  enum Timeline: Sendable {
    case photos, media

    var title: LocalizedStringKey { self == .media ? "Media timeline" : "Photo timeline" }
  }
  var timeline: Timeline?

  var isActive: Bool { timeline != nil || type != nil || modified != nil }

  func includes(_ item: CloudItem, at now: Date) -> Bool {
    guard isActive else { return true }
    guard !item.isFolder, !item.isEncryptedBoundary else { return false }
    if let timeline {
      // The browser has already applied the user's hidden-file setting.
      guard
        FolderPhotoTimelineDay.includes(
          item, display: BrowserFileDisplay(showHidden: true), includeVideos: timeline == .media)
      else { return false }
    } else if let type, !type.matches(item) {
      return false
    }
    if let modified {
      guard let date = item.modifiedAt else { return false }
      return (0...modified.interval).contains(now.timeIntervalSince(date))
    }
    return true
  }
}

struct FolderQuickFilterControls: View {
  @Environment(\.raiunTheme) private var theme
  @Binding var filter: FolderQuickFilter
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @State private var expanded: Control?
  let showFilters: Bool

  private enum Control {
    case type, modified
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if dynamicTypeSize.isAccessibilitySize {
        VStack(alignment: .leading, spacing: 0) { controls }
      } else {
        HStack(spacing: 12) { controls }
      }
      if let expanded, showFilters {
        options(for: expanded)
          .padding(.horizontal, 8)
          .background {
            RaiunMenuBackground().clipShape(RoundedRectangle(cornerRadius: 12))
          }
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal)
    .onChange(of: showFilters) { _, visible in
      if !visible { expanded = nil }
    }
  }

  @ViewBuilder private var controls: some View {
    if showFilters {
      if filter.timeline != nil {
        Button("Show files", systemImage: "list.bullet") {
          expanded = nil
          filter.timeline = nil
        }
        .font(.callout)
        .frame(minHeight: 44)
        .buttonStyle(.borderless)
        .accessibilityIdentifier("files.filter.show-files")
      } else {
        control(
          filter.type?.filterLabel ?? "File type", name: "File type",
          selection: filter.type?.filterLabel ?? "Any", icon: "line.3.horizontal.decrease.circle",
          id: "files.filter.type", control: .type)
      }
      control(
        filter.modified?.label ?? "Date modified", name: "Date modified",
        selection: filter.modified?.label ?? "Any", icon: "line.3.horizontal.decrease.circle",
        id: "files.filter.modified", control: .modified)
    }
  }

  private func control(
    _ title: LocalizedStringKey, name: LocalizedStringKey, selection: LocalizedStringKey,
    icon: String, id: String, control: Control
  ) -> some View {
    Button {
      expanded = expanded == control ? nil : control
    } label: {
      HStack(spacing: 5) {
        Image(systemName: icon).accessibilityHidden(true)
        Text(title)
          .foregroundStyle(Color(uiColor: .label))
          .fixedSize(horizontal: false, vertical: true)
      }
      .font(.callout)
      .foregroundStyle(theme.accent)
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(Text(name))
    .accessibilityValue(Text(selection))
    .accessibilityIdentifier(id)
  }

  @ViewBuilder private func options(for control: Control) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("This folder only")
        .font(.caption)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
      switch control {
      case .type:
        option("Photo timeline", id: "files.filter.photo-timeline", selected: false) {
          filter.timeline = .photos
        }
        option("Media timeline", id: "files.filter.media-timeline", selected: false) {
          filter.timeline = .media
        }
        option("Any", id: "files.filter.type.any", selected: filter.type == nil) {
          filter.type = nil
        }
        ForEach(FolderFileKind.allCases, id: \.self) { type in
          option(type.filterLabel, id: "files.filter.type.\(type)", selected: filter.type == type) {
            filter.type = type
          }
        }
      case .modified:
        option("Any", id: "files.filter.modified.any", selected: filter.modified == nil) {
          filter.modified = nil
        }
        ForEach(FolderQuickFilter.Modified.allCases, id: \.self) { modified in
          option(
            modified.label, id: "files.filter.modified.\(modified)",
            selected: filter.modified == modified
          ) {
            filter.modified = modified
          }
        }
      }
    }
  }

  private func option(
    _ title: LocalizedStringKey, id: String, selected: Bool, action: @escaping @MainActor () -> Void
  ) -> some View {
    Button {
      action()
      expanded = nil
    } label: {
      HStack {
        Text(title).fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 8)
        if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
      }
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier(id)
  }
}

enum FolderFileKind: CaseIterable, Hashable, Sendable {
  case image, video, audio, pdf, notes, archives, forms, drawings

  func matches(_ item: CloudItem) -> Bool {
    switch self {
    case .image: item.listedFileType == .image
    case .video: item.listedFileType == .video
    case .audio: item.listedFileType == .audio
    case .pdf: item.listedFileType == .pdf
    case .notes:
      ["ocnote", "md", "markdown"].contains((item.name as NSString).pathExtension.lowercased())
    case .archives: OpenCloudWebApp.forFile(item.name) == .archive
    case .forms: OpenCloudWebApp.forFile(item.name) == .forms
    case .drawings:
      OpenCloudWebApp.forFile(item.name) == .excalidraw
        || OpenCloudWebApp.forFile(item.name) == .drawIO
    }
  }

  var filterLabel: LocalizedStringKey {
    switch self {
    case .image: "Images"
    case .video: "Videos"
    case .audio: "Audio"
    case .pdf: "PDF"
    case .notes: "Notes"
    case .archives: "Archives"
    case .forms: "Forms"
    case .drawings: "Drawings"
    }
  }
}
