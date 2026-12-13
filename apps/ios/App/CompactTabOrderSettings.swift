import SwiftUI

extension CompactTabDestination {
  var title: LocalizedStringKey { LocalizedStringKey(titleResource.key) }

  var titleResource: LocalizedStringResource {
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
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.raiunTheme) private var theme
  @AppStorage(CompactTabOrder.storageKey) private var storedOrder = ""
  @AppStorage(CompactTabOrder.legacyStorageKey) private var legacyOrder = ""
  @State private var draft = CompactTabOrder.defaults
  // Native handles and tap targets occupy the same trailing space on small phones.
  @State private var editMode: EditMode = .active
  private var usesArrows: Bool { !editMode.isEditing }

  var body: some View {
    List {
      Section {
        ForEach(draft, id: \.self) { destination in
          row(destination, pinned: true)
            .accessibilityActions {
              if !usesArrows && draft.first != destination {
                Button("Move up") { move(destination, by: -1) }
              }
              if !usesArrows && draft.last != destination {
                Button("Move down") { move(destination, by: 1) }
              }
            }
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
            Button(usesArrows ? "Use drag handles" : "Use arrows") {
              editMode = editMode.isEditing ? .inactive : .active
            }
            .textCase(nil)
            .fixedSize(horizontal: false, vertical: true)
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
          // Finish the list edit and dock update together before returning to Appearance.
          var transaction = Transaction()
          transaction.disablesAnimations = true
          withTransaction(transaction) {
            editMode = .inactive
            storedOrder = CompactTabOrder.encode(draft)
            dismiss()
          }
        }
        .accessibilityIdentifier("settings.tab-order.save")
      }
    }
    .onAppear {
      editMode = .active
      draft = CompactTabOrder.destinations(from: storedOrder, legacy: legacyOrder)
    }
  }

  private func row(_ destination: CompactTabDestination, pinned: Bool) -> some View {
    let outline = pinned && !usesArrows
    var sectionEdges: Edge.Set = []
    if #available(iOS 26.0, *), outline {
      if draft.first == destination { sectionEdges.insert(.top) }
      if draft.last == destination { sectionEdges.insert(.bottom) }
    }
    let layout =
      dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
      : AnyLayout(HStackLayout(spacing: 4))
    return layout {
      pinToggle(destination, pinned: pinned)
      if pinned && usesArrows {
        reorderButtons(destination)
      }
    }
    .frame(minHeight: 44)
    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
    .raiunSettingsRowSurface(outline: outline, sectionEdges: sectionEdges)
    .listRowSeparator(outline ? .hidden : .automatic)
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

  private func reorderButtons(_ destination: CompactTabDestination) -> some View {
    HStack(spacing: 0) {
      Button {
        move(destination, by: -1)
      } label: {
        Label("Move up", systemImage: "arrow.up")
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(Rectangle())
      }
      .disabled(draft.first == destination)
      .accessibilityLabel(Text("Move \(Text(destination.title)) up"))
      .accessibilityIdentifier("settings.tab-order.\(destination.rawValue).move-up")
      Button {
        move(destination, by: 1)
      } label: {
        Label("Move down", systemImage: "arrow.down")
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(Rectangle())
      }
      .disabled(draft.last == destination)
      .accessibilityLabel(Text("Move \(Text(destination.title)) down"))
      .accessibilityIdentifier("settings.tab-order.\(destination.rawValue).move-down")
    }
    .labelStyle(.iconOnly)
    .buttonStyle(.borderless)
    .tint(theme.accent)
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
