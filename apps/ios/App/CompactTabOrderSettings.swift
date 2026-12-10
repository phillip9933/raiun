import SwiftUI

extension CompactTabDestination {
  var title: LocalizedStringKey {
    switch self {
    case .files: "Files"
    case .offline: "Offline"
    case .transfers: "Transfers"
    case .settings: "Settings"
    }
  }

  var systemImage: String {
    switch self {
    case .files: "folder"
    case .offline: "arrow.down.circle"
    case .transfers: "arrow.up.arrow.down"
    case .settings: "gearshape"
    }
  }
}

struct CompactTabOrderSettings: View {
  @Environment(\.dismiss) private var dismiss
  @AppStorage(CompactTabOrder.storageKey) private var storedOrder = CompactTabOrder.defaultValue
  @State private var draft = CompactTabDestination.allCases

  var body: some View {
    List {
      ForEach(draft, id: \.self) { destination in
        VStack(alignment: .leading, spacing: 8) {
          Label(destination.title, systemImage: destination.systemImage)
            .fixedSize(horizontal: false, vertical: true)
          ViewThatFits(in: .horizontal) {
            HStack {
              moveButton(destination, offset: -1, title: "Move up", image: "arrow.up")
              moveButton(destination, offset: 1, title: "Move down", image: "arrow.down")
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading) {
              moveButton(destination, offset: -1, title: "Move up", image: "arrow.up")
              moveButton(destination, offset: 1, title: "Move down", image: "arrow.down")
            }
          }
        }
        .padding(.vertical, 4)
      }
    }
    .navigationTitle("Tab order")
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
    .onAppear { draft = CompactTabOrder.destinations(from: storedOrder) }
  }

  private func moveButton(
    _ destination: CompactTabDestination, offset: Int, title: LocalizedStringKey, image: String
  ) -> some View {
    Button {
      draft = CompactTabOrder.moving(destination, by: offset, in: draft)
    } label: {
      Label(title, systemImage: image)
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: 44)
    }
    .buttonStyle(.bordered)
    .disabled(offset < 0 ? draft.first == destination : draft.last == destination)
    .accessibilityLabel(Text(title))
    .accessibilityValue(Text(destination.title))
    .accessibilityIdentifier(
      "settings.tab-order.\(destination.rawValue).\(offset < 0 ? "up" : "down")")
  }
}
