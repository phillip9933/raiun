import SwiftUI

struct BrowserHomeLayoutEditor: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.raiunTheme) private var theme
  @State private var draft: BrowserHomeLayout
  private let save: @MainActor (BrowserHomeLayout) -> Void

  init(layout: BrowserHomeLayout, save: @escaping @MainActor (BrowserHomeLayout) -> Void) {
    _draft = State(initialValue: layout)
    self.save = save
  }

  var body: some View {
    List {
      Section {
        Toggle("Start on Home", isOn: $draft.startOnHome)
          .accessibilityIdentifier("home.customize.startOnHome")
          .raiunSettingsRowSurface()
      }
      Section {
        ForEach(draft.sections, id: \.self) { section in
          visibleRow(section)
            .raiunSettingsRowSurface()
        }
      } header: {
        Text("Visible sections")
      } footer: {
        Text("Keep at least one section on Home.")
          .fixedSize(horizontal: false, vertical: true)
      }
      let hidden = BrowserHomeSection.allCases.filter { !draft.sections.contains($0) }
      if !hidden.isEmpty {
        Section("Available") {
          ForEach(hidden, id: \.self) { section in
            visibilityToggle(section)
              .raiunSettingsRowSurface()
          }
        }
      }
    }
    .environment(\.defaultMinListRowHeight, 48)
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .navigationTitle("Customize Home")
    .navigationBarTitleDisplayMode(.inline)
    .navigationBarBackButtonHidden(true)
    .opaqueNavigationBarOnModernIOS()
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel", role: .cancel) { dismiss() }
          .accessibilityIdentifier("home.customize.cancel")
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Save") {
          save(draft)
          dismiss()
        }
        .accessibilityIdentifier("home.customize.save")
      }
    }
  }

  private func visibleRow(_ section: BrowserHomeSection) -> some View {
    let layout =
      dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
      : AnyLayout(HStackLayout(spacing: 4))
    return layout {
      visibilityToggle(section)
      HStack(spacing: 0) {
        Button {
          draft.move(section, by: -1)
        } label: {
          Label("Move up", systemImage: "arrow.up")
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("Move \(Text(section.title)) up"))
        .accessibilityIdentifier("home.customize.\(section.rawValue).move-up")
        .disabled(draft.sections.first == section)

        Button {
          draft.move(section, by: 1)
        } label: {
          Label("Move down", systemImage: "arrow.down")
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("Move \(Text(section.title)) down"))
        .accessibilityIdentifier("home.customize.\(section.rawValue).move-down")
        .disabled(draft.sections.last == section)
      }
      .labelStyle(.iconOnly)
      .buttonStyle(.borderless)
      .tint(theme.accent)
    }
  }

  private func visibilityToggle(_ section: BrowserHomeSection) -> some View {
    Toggle(
      isOn: Binding(
        get: { draft.sections.contains(section) },
        set: { draft.setVisible(section, $0) })
    ) {
      Text(section.title).fixedSize(horizontal: false, vertical: true)
    }
    .frame(minHeight: 44)
    .tint(theme.accent)
    .disabled(draft.sections == [section])
    .accessibilityIdentifier("home.customize.\(section.rawValue).visible")
  }
}
