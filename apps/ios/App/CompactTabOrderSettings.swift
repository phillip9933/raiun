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
        Text("Pinned")
      } footer: {
        Text("Choose 3 to 5 items. Other items stay in the menu.")
      }
      Section("Available") {
        ForEach(CompactTabDestination.allCases.filter { !draft.contains($0) }, id: \.self) {
          row($0, pinned: false)
        }
      }
    }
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
    HStack(spacing: 8) {
      Label(destination.title, systemImage: destination.systemImage)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("settings.tab-order.\(destination.rawValue)")
      Spacer(minLength: 0)
      Button {
        draft = CompactTabOrder.toggling(destination, in: draft)
      } label: {
        Image(systemName: pinned ? "minus.circle" : "plus.circle")
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .disabled(
        pinned ? draft.count <= CompactTabOrder.minCount : draft.count >= CompactTabOrder.maxCount
      )
      .accessibilityLabel(pinned ? Text("Unpin") : Text("Pin"))
      .accessibilityValue(Text(destination.title))
      .accessibilityIdentifier("settings.tab-order.\(destination.rawValue).pin")
    }
    .frame(minHeight: 44)
  }

  private func move(_ destination: CompactTabDestination, by offset: Int) {
    draft = CompactTabOrder.moving(destination, by: offset, in: draft)
  }
}
