import SwiftUI

extension CompactTabDestination {
  var title: LocalizedStringKey {
    switch self {
    case .recents: "Recents"
    case .favorites: "Favorites"
    case .personal: "Personal"
    case .shares: "Shares"
    case .spaces: "Spaces"
    case .offline: "Offline"
    case .transfers: "Transfers"
    }
  }

  var systemImage: String {
    switch self {
    case .recents: "clock"
    case .favorites: "star"
    case .personal: "folder"
    case .shares: "person.2"
    case .spaces: "externaldrive.badge.icloud"
    case .offline: "arrow.down.circle"
    case .transfers: "arrow.up.arrow.down"
    }
  }
}

struct CompactTabOrderSettings: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunTheme) private var theme
  @AppStorage(CompactTabOrder.storageKey) private var storedOrder = ""
  @AppStorage(CompactTabOrder.legacyStorageKey) private var legacyOrder = ""
  @State private var draft = CompactTabOrder.defaults

  var body: some View {
    List {
      Section {
        ForEach(draft, id: \.self) { destination in
          row(destination, pinned: true)
            .accessibilityAction(named: Text("Move up")) { move(destination, by: -1) }
            .accessibilityAction(named: Text("Move down")) { move(destination, by: 1) }
        }
        .onMove { offsets, index in draft.move(fromOffsets: offsets, toOffset: index) }
      } header: {
        VStack(alignment: .leading, spacing: 8) {
          Text("Choose 3 to 5 items. Other items stay in the menu.")
            .font(.footnote)
            .foregroundStyle(theme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
            .textCase(nil)
          Text("Pinned")
        }
      }
      Section("Available") {
        ForEach(CompactTabDestination.allCases.filter { !draft.contains($0) }, id: \.self) {
          row($0, pinned: false)
        }
      }
    }
    .accessibilityIdentifier("settings.tab-order.list")
    .scrollContentBackground(.hidden)
    .background(theme.canvas)
    .environment(\.editMode, .constant(.active))
    .navigationTitle("Bottom navigation")
    .navigationBarTitleDisplayMode(.inline)
    .navigationBarBackButtonHidden(true)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") { dismiss() }
          .accessibilityIdentifier("settings.tab-order.cancel")
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Save") {
          storedOrder = CompactTabOrder.encode(draft)
          dismiss()
        }
        .accessibilityIdentifier("settings.tab-order.save")
      }
    }
    .onAppear { draft = CompactTabOrder.destinations(from: storedOrder, legacy: legacyOrder) }
  }

  private func row(_ destination: CompactTabDestination, pinned: Bool) -> some View {
    HStack {
      Toggle(
        isOn: Binding(
          get: { draft.contains(destination) },
          set: { isPinned in
            guard isPinned != draft.contains(destination) else { return }
            draft = CompactTabOrder.toggling(destination, in: draft)
          })
      ) {
        Text(destination.title)
          .font(.body)
          .fixedSize(horizontal: false, vertical: true)
      }
      .tint(theme.accent)
      .disabled(
        pinned ? draft.count <= CompactTabOrder.minCount : draft.count >= CompactTabOrder.maxCount
      )
      .accessibilityIdentifier("settings.tab-order.\(destination.rawValue).pin")
    }
    .frame(minHeight: 44)
  }

  private func move(_ destination: CompactTabDestination, by offset: Int) {
    draft = CompactTabOrder.moving(destination, by: offset, in: draft)
  }
}
