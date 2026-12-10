import Foundation
import RaiunCore
import SwiftUI

struct OfflineFileControls: View {
  @Environment(\.raiunCompactDrawerIsOpen) private var drawerOpen
  @FocusState private var searchFocused: Bool
  @Binding var query: String
  @Binding var sort: OfflineFileSort
  @Binding var ascending: Bool
  @Binding var layout: BrowserFileLayout

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Image(systemName: "magnifyingglass").accessibilityHidden(true)
        TextField("Search offline files", text: $query)
          .focused($searchFocused)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .submitLabel(.search)
          .onSubmit { searchFocused = false }
          .accessibilityIdentifier("offline.search")
        if !query.isEmpty {
          Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
            .labelStyle(.iconOnly)
            .frame(minWidth: 44, minHeight: 44)
        }
      }
      HStack {
        Menu {
          Picker("Sort", selection: $sort) {
            ForEach(OfflineFileSort.allCases, id: \.self) { choice in
              Text(choice.label).tag(choice)
            }
          }
          Button(ascending ? "Descending" : "Ascending") { ascending.toggle() }
        } label: {
          HStack {
            Text(sort.label)
            Image(systemName: ascending ? "arrow.up" : "arrow.down")
          }
          .frame(minHeight: 44)
        }
        .accessibilityLabel("Sort")
        .accessibilityValue(Text(sort.label) + Text(ascending ? "Ascending" : "Descending"))
        .accessibilityIdentifier("offline.sort")
        Spacer(minLength: 8)
        Button {
          layout = layout.next
        } label: {
          Label(layout.next.title, systemImage: layout.next.image)
            .labelStyle(.iconOnly)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(layout.next.title))
        .accessibilityValue(Text(layout.title))
        .accessibilityIdentifier("offline.layout")
      }
    }
    .onChange(of: drawerOpen) { _, open in
      if open { searchFocused = false }
    }
  }
}

enum OfflineFileSort: String, CaseIterable, Hashable {
  case name, modified, created, saved, size, type

  var label: LocalizedStringKey {
    switch self {
    case .name: "Name"
    case .modified: "Date modified"
    case .created: "Date created"
    case .saved: "Date saved"
    case .size: "Size"
    case .type: "File type"
    }
  }

  func ordered(_ records: [OfflineRecord], ascending: Bool) -> [OfflineRecord] {
    records.sorted { lhs, rhs in
      let order: ComparisonResult
      switch self {
      case .name: order = lhs.item.name.localizedStandardCompare(rhs.item.name)
      case .modified:
        order = compare(
          lhs.item.modifiedAt?.timeIntervalSince1970 ?? 0,
          rhs.item.modifiedAt?.timeIntervalSince1970 ?? 0)
      case .created:
        order = compare(
          lhs.item.listedCreationDate?.timeIntervalSince1970 ?? 0,
          rhs.item.listedCreationDate?.timeIntervalSince1970 ?? 0)
      case .saved: order = compare(lhs.savedAt, rhs.savedAt)
      case .size: order = compare(lhs.item.size ?? 0, rhs.item.size ?? 0)
      case .type:
        order = (lhs.item.name as NSString).pathExtension.localizedStandardCompare(
          (rhs.item.name as NSString).pathExtension)
      }
      let resolved =
        order == .orderedSame ? lhs.item.name.localizedStandardCompare(rhs.item.name) : order
      if resolved == .orderedSame { return lhs.id < rhs.id }
      return ascending ? resolved == .orderedAscending : resolved == .orderedDescending
    }
  }

  private func compare<Value: Comparable>(_ lhs: Value, _ rhs: Value) -> ComparisonResult {
    lhs == rhs ? .orderedSame : lhs < rhs ? .orderedAscending : .orderedDescending
  }
}
