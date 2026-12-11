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
  @State private var editMode: EditMode = .inactive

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
          Text(
            draft.count == CompactTabOrder.maxCount
              ? "Unpin a tab to add another."
              : "Choose 3 to 5 items. Other items stay in the menu."
          )
          .font(.footnote)
          .foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
          .textCase(nil)
          HStack {
            Text("Pinned")
            Spacer(minLength: 8)
            Button(editMode.isEditing ? "Done" : "Reorder tabs") {
              editMode = editMode.isEditing ? .inactive : .active
            }
            .textCase(nil)
            .frame(minHeight: 44)
            .accessibilityIdentifier("settings.tab-order.reorder")
          }
        }
      }
      Section("Available") {
        ForEach(CompactTabDestination.allCases.filter { !draft.contains($0) }, id: \.self) {
          row($0, pinned: false)
        }
      }
    }
    .accessibilityIdentifier("settings.tab-order.list")
    .environment(\.defaultMinListRowHeight, 52)
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .environment(\.editMode, $editMode)
    .navigationTitle("Bottom navigation")
    .navigationBarTitleDisplayMode(.inline)
    .navigationBarBackButtonHidden(true)
    .opaqueNavigationBarOnModernIOS()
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
    .onAppear {
      editMode = .inactive
      draft = CompactTabOrder.destinations(from: storedOrder, legacy: legacyOrder)
    }
  }

  private func row(_ destination: CompactTabDestination, pinned: Bool) -> some View {
    HStack {
      if pinned && editMode.isEditing {
        reorderMenu(destination)
        pinToggle(destination, pinned: pinned).labelsHidden()
      } else {
        pinToggle(destination, pinned: pinned)
      }
    }
    .frame(minHeight: 44)
    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
    .raiunSettingsRowSurface()
  }

  private func pinToggle(_ destination: CompactTabDestination, pinned: Bool) -> some View {
    Toggle(
      isOn: Binding(
        get: { draft.contains(destination) },
        set: { isPinned in
          guard isPinned != draft.contains(destination) else { return }
          draft = CompactTabOrder.toggling(destination, in: draft)
        })
    ) {
      destinationLabel(destination)
    }
    .tint(theme.accent)
    .disabled(
      pinned ? draft.count <= CompactTabOrder.minCount : draft.count >= CompactTabOrder.maxCount
    )
    .accessibilityLabel(Text(destination.title))
    .accessibilityIdentifier("settings.tab-order.\(destination.rawValue).pin")
  }

  private func reorderMenu(_ destination: CompactTabDestination) -> some View {
    Menu {
      Button("Move up", systemImage: "arrow.up") { move(destination, by: -1) }
        .disabled(draft.first == destination)
        .accessibilityIdentifier("settings.tab-order.\(destination.rawValue).move-up")
      Button("Move down", systemImage: "arrow.down") { move(destination, by: 1) }
        .disabled(draft.last == destination)
        .accessibilityIdentifier("settings.tab-order.\(destination.rawValue).move-down")
    } label: {
      HStack(spacing: 8) {
        destinationLabel(destination)
        Image(systemName: "chevron.up.chevron.down")
          .font(.caption.weight(.semibold))
          .foregroundStyle(theme.accent)
          .accessibilityHidden(true)
      }
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(Text(destination.title))
    .accessibilityIdentifier("settings.tab-order.\(destination.rawValue).move-menu")
  }

  private func destinationLabel(_ destination: CompactTabDestination) -> some View {
    Text(destination.title)
      .font(.body)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func move(_ destination: CompactTabDestination, by offset: Int) {
    draft = CompactTabOrder.moving(destination, by: offset, in: draft)
  }
}
