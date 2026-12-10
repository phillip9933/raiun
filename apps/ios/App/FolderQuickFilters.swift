import Foundation
import RaiunCore
import SwiftUI

struct FolderQuickFilterScope: Equatable {
  let accessEpoch: UUID
  let accountID: String
  let spaceID: String
  let folder: Data
}

struct ScopedFolderQuickFilter {
  let scope: FolderQuickFilterScope
  let selection: FolderQuickFilter
}

struct FolderQuickFilter: Equatable {
  enum Modified: CaseIterable, Hashable {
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

  var type: CloudItem.ListedFileType?
  var modified: Modified?

  var isActive: Bool { type != nil || modified != nil }

  func includes(_ item: CloudItem, at now: Date) -> Bool {
    guard isActive else { return true }
    guard !item.isFolder, !item.isEncryptedBoundary else { return false }
    if let type, item.listedFileType != type { return false }
    if let modified {
      guard let date = item.modifiedAt else { return false }
      return (0...modified.interval).contains(now.timeIntervalSince(date))
    }
    return true
  }
}

struct FolderQuickFilterControls: View {
  @Binding var filter: FolderQuickFilter
  let showFilters: Bool
  let sort: BrowserFolderSort
  let selectSort: @MainActor (BrowserFolderSort) -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 12) {
        controls
      }
      .fixedSize(horizontal: true, vertical: false)
      VStack(alignment: .leading, spacing: 0) {
        controls
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal)
  }

  @ViewBuilder private var controls: some View {
    if showFilters {
      typeMenu
      modifiedMenu
    }
    FolderSortMenu(sort: sort, select: selectSort)
  }

  private var typeMenu: some View {
    Menu {
      Section("This folder only") {
        option("Any", id: "files.filter.type.any", selected: filter.type == nil) {
          filter.type = nil
        }
        ForEach(CloudItem.ListedFileType.allCases, id: \.self) { type in
          option(
            type.filterLabel, id: "files.filter.type.\(type)", selected: filter.type == type
          ) {
            filter.type = type
          }
        }
      }
    } label: {
      label(filter.type?.filterLabel ?? "File type", active: filter.type != nil)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("File type")
    .accessibilityValue(Text(filter.type?.filterLabel ?? "Any"))
    .accessibilityIdentifier("files.filter.type")
  }

  private var modifiedMenu: some View {
    Menu {
      Section("This folder only") {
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
    } label: {
      label(filter.modified?.label ?? "Date modified", active: filter.modified != nil)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Date modified")
    .accessibilityValue(Text(filter.modified?.label ?? "Any"))
    .accessibilityIdentifier("files.filter.modified")
  }

  private func option(
    _ title: LocalizedStringKey, id: String, selected: Bool, action: @escaping @MainActor () -> Void
  ) -> some View {
    Button(action: action) {
      if selected {
        Label(title, systemImage: "checkmark")
      } else {
        Text(title)
      }
    }
    .accessibilityIdentifier(id)
  }

  private func label(_ title: LocalizedStringKey, active: Bool) -> some View {
    Label {
      Text(title).fixedSize(horizontal: false, vertical: true)
    } icon: {
      Image(
        systemName: active
          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
      )
    }
    .font(.callout)
    .frame(minHeight: 44)
    .contentShape(Rectangle())
  }
}

private extension CloudItem.ListedFileType {
  var filterLabel: LocalizedStringKey {
    switch self {
    case .image: "Images"
    case .video: "Videos"
    case .audio: "Audio"
    case .pdf: "PDF"
    }
  }
}
