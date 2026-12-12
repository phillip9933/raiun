import Foundation
import RaiunCore
import SwiftUI

struct SearchResultFilters {
  enum ItemType: CaseIterable, Hashable {
    case files, folders, images, videos, audio, pdf

    func matches(_ locator: SearchLocator) -> Bool {
      if locator.isFolder { return self == .folders }
      switch self {
      case .files: return true
      case .folders: return false
      case .images: return locator.listedFileType == .image
      case .videos: return locator.listedFileType == .video
      case .audio: return locator.listedFileType == .audio
      case .pdf: return locator.listedFileType == .pdf
      }
    }
  }

  enum Size: CaseIterable, Hashable {
    case small, medium, large

    private static let megabyte: Int64 = 1_000_000

    func matches(_ locator: SearchLocator) -> Bool {
      guard !locator.isFolder, let bytes = locator.size, bytes > 0 else { return false }
      switch self {
      case .small: return bytes < Self.megabyte
      case .medium: return (Self.megabyte..<(10 * Self.megabyte)).contains(bytes)
      case .large: return bytes >= 10 * Self.megabyte
      }
    }
  }

  enum Modified: Int, CaseIterable {
    case week = 7
    case month = 30

    func matches(_ locator: SearchLocator, now: Date) -> Bool {
      guard let date = locator.modifiedAt, date.timeIntervalSince1970 > 0 else { return false }
      return (0...TimeInterval(rawValue * 86_400)).contains(now.timeIntervalSince(date))
    }
  }

  var type: ItemType?
  var size: Size?
  var modified: Modified?

  var activeCount: Int {
    (type == nil ? 0 : 1) + (size == nil ? 0 : 1) + (modified == nil ? 0 : 1)
  }

  func apply(to locators: [SearchLocator], now: Date) -> [SearchLocator] {
    guard activeCount > 0 else { return locators }
    return locators.filter { locator in
      (type?.matches(locator) ?? true)
        && (size?.matches(locator) ?? true)
        && (modified?.matches(locator, now: now) ?? true)
    }
  }
}

struct SearchResultFilterControls: View {
  @Environment(\.raiunTheme) private var theme
  @Binding var filters: SearchResultFilters
  let onExpand: () -> Void
  @State private var expanded = false
  @State private var openFilter: String?

  init(filters: Binding<SearchResultFilters>, onExpand: @escaping () -> Void) {
    _filters = filters
    self.onExpand = onExpand
  }

  private var filterTitle: String {
    if filters.activeCount > 0 {
      return String(localized: "Filter server results (\(filters.activeCount))")
    }
    return String(localized: "Filter server results")
  }

  var body: some View {
    DisclosureGroup(isExpanded: $expanded) {
      VStack(alignment: .leading) {
        picker("Item type", selection: $filters.type, id: "type") { choice in
          switch choice {
          case .files: "Files"
          case .folders: "Folders"
          case .images: "Images"
          case .videos: "Videos"
          case .audio: "Audio"
          case .pdf: "PDF"
          }
        }
        picker("Size", selection: $filters.size, id: "size") { choice in
          switch choice {
          case .small: "Under 1 MB"
          case .medium: "1 MB to under 10 MB"
          case .large: "10 MB and above"
          }
        }
        picker("Date modified", selection: $filters.modified, id: "modified") { choice in
          switch choice {
          case .week: "Past 7 days"
          case .month: "Past 30 days"
          }
        }
        Button("Reset filters") { filters = SearchResultFilters() }
          .buttonStyle(.borderless)
          .frame(minHeight: 44)
          .disabled(filters.activeCount == 0)
          .accessibilityIdentifier("search.account.filters.reset")
      }
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "line.3.horizontal.decrease.circle")
          .foregroundStyle(theme.accent)
          .accessibilityHidden(true)
        PreferredSizeNotice(text: filterTitle, identifier: "search.account.filters")
          .layoutPriority(1)
      }
      .frame(minHeight: 44)
      .accessibilityLabel(Text(verbatim: filterTitle))
      .accessibilityIdentifier("search.account.filters")
    }
    .onChange(of: expanded) { _, current in
      if current { onExpand() } else { openFilter = nil }
    }
  }

  private func picker<Choice: CaseIterable & Hashable>(
    _ title: LocalizedStringKey, selection: Binding<Choice?>, id: String,
    label: @escaping (Choice) -> LocalizedStringKey
  ) -> some View {
    let current = selection.wrappedValue.map(label) ?? "Any"
    let showingOptions = openFilter == id
    // Stay in the search list. Presenting a second system menu here can
    // interrupt the compact search session during a window transition.
    return VStack(alignment: .leading, spacing: 0) {
      Button {
        openFilter = showingOptions ? nil : id
      } label: {
        HStack {
          VStack(alignment: .leading, spacing: 4) {
            Text(title).foregroundStyle(theme.mutedText)
            Text(current).foregroundStyle(theme.accent)
          }
          .fixedSize(horizontal: false, vertical: true)
          Spacer()
          Image(systemName: showingOptions ? "chevron.up" : "chevron.down")
            .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
      }
      .accessibilityLabel(Text(title))
      .accessibilityValue(Text(current))
      .accessibilityIdentifier("search.account.filters.\(id)")
      if showingOptions {
        ForEach([Optional<Choice>.none] + Choice.allCases.map { Optional($0) }, id: \.self) {
          option in
          let selected = selection.wrappedValue == option
          Button {
            selection.wrappedValue = option
            openFilter = nil
          } label: {
            HStack {
              Text(option.map(label) ?? "Any").fixedSize(horizontal: false, vertical: true)
              Spacer()
              if selected {
                Image(systemName: "checkmark").foregroundStyle(theme.accent)
                  .accessibilityHidden(true)
              }
            }
            .padding(.leading, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
          }
          .accessibilityAddTraits(selected ? .isSelected : [])
        }
      }
    }
    .buttonStyle(.plain)
  }
}
