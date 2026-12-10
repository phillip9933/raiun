import RaiunCore
import SwiftUI
import UIKit

extension RaiunPalette {
  var title: LocalizedStringKey {
    switch self {
    case .storm: "Storm"
    case .ocean: "Ocean"
    case .forest: "Forest"
    case .sunset: "Sunset"
    case .orchid: "Orchid"
    case .custom: "Custom"
    }
  }
}

struct RaiunPaletteSwatches: View {
  let selection: RaiunPaletteSelection
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let colors = selection.resolved(dark: colorScheme == .dark)
    HStack(spacing: 4) {
      swatch(colors.primary)
      swatch(colors.secondary)
      swatch(colors.tertiary)
    }
    .accessibilityHidden(true)
  }

  private func swatch(_ rgb: Int) -> some View {
    Circle()
      .fill(RaiunAppPalette.color(rgb))
      .overlay(Circle().strokeBorder(.primary.opacity(0.25), lineWidth: 1))
      .frame(width: 20, height: 20)
  }
}

struct RaiunPaletteSettings: View {
  let selection: RaiunPaletteSelection
  let onSave: (RaiunPaletteSelection) -> Void
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @State private var palette: RaiunPalette
  @State private var primary: String
  @State private var secondary: String
  @State private var tertiary: String

  init(selection: RaiunPaletteSelection, onSave: @escaping (RaiunPaletteSelection) -> Void) {
    self.selection = selection
    self.onSave = onSave
    _palette = State(initialValue: selection.palette)
    _primary = State(initialValue: RaiunPaletteSelection.hex(selection.seeds.primary))
    _secondary = State(initialValue: RaiunPaletteSelection.hex(selection.seeds.secondary))
    _tertiary = State(initialValue: RaiunPaletteSelection.hex(selection.seeds.tertiary))
  }

  private var customSeeds: RaiunPaletteSeeds? {
    guard let primary = RaiunPaletteSelection.parseHex(primary),
      let secondary = RaiunPaletteSelection.parseHex(secondary),
      let tertiary = RaiunPaletteSelection.parseHex(tertiary)
    else { return nil }
    return RaiunPaletteSeeds(primary: primary, secondary: secondary, tertiary: tertiary)
  }

  var body: some View {
    Form {
      Section("Color palette") {
        ForEach(RaiunPalette.allCases, id: \.self) { option in
          Button {
            palette = option
          } label: {
            paletteRow(option)
          }
          .foregroundStyle(.primary)
          .accessibilityLabel(Text(option.title))
          .accessibilityAddTraits(palette == option ? [.isSelected] : [])
          .accessibilityIdentifier("settings.palette.\(option.rawValue)")
          .raiunSettingsRowSurface()
        }
      }
      if palette == .custom {
        Section {
          colorField("Primary color", value: $primary, identifier: "primary")
            .raiunSettingsRowSurface()
          colorField("Secondary color", value: $secondary, identifier: "secondary")
            .raiunSettingsRowSurface()
          colorField("Tertiary color", value: $tertiary, identifier: "tertiary")
            .raiunSettingsRowSurface()
        } header: {
          Text("Custom colors")
        } footer: {
          Text("Colors adjust for readability in light and dark mode.")
        }
      }
    }
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .navigationTitle("Color palette")
    .navigationBarTitleDisplayMode(.inline)
    .navigationBarBackButtonHidden(true)
    .opaqueNavigationBarOnModernIOS()
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") { dismiss() }
          .accessibilityIdentifier("settings.palette.cancel")
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Save") {
          guard palette != .custom || customSeeds != nil else { return }
          onSave(RaiunPaletteSelection(palette: palette, seeds: customSeeds ?? selection.seeds))
          dismiss()
        }
        .disabled(palette == .custom && customSeeds == nil)
        .accessibilityIdentifier("settings.palette.save")
      }
    }
  }

  private func paletteRow(_ option: RaiunPalette) -> some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 8) {
        Text(option.title).fixedSize(horizontal: false, vertical: true)
        if dynamicTypeSize.isAccessibilitySize {
          RaiunPaletteSwatches(selection: preview(option))
        }
      }
      Spacer(minLength: 8)
      if !dynamicTypeSize.isAccessibilitySize {
        RaiunPaletteSwatches(selection: preview(option))
      }
      Image(systemName: palette == option ? "checkmark.circle.fill" : "circle")
        .foregroundStyle(palette == option ? theme.accent : theme.mutedText)
        .accessibilityHidden(true)
    }
    .frame(minHeight: 44)
    .contentShape(Rectangle())
  }

  private func preview(_ option: RaiunPalette) -> RaiunPaletteSelection {
    RaiunPaletteSelection(palette: option, seeds: customSeeds ?? selection.seeds)
  }

  private func colorField(
    _ title: LocalizedStringKey, value: Binding<String>, identifier: String
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      ColorPicker(title, selection: colorBinding(value), supportsOpacity: false)
        .frame(minHeight: 44)
        .accessibilityIdentifier("settings.palette.\(identifier).picker")
      TextField(title, text: value)
        .textInputAutocapitalization(.characters)
        .autocorrectionDisabled()
        .keyboardType(.asciiCapable)
        .font(.body.monospaced())
        .frame(minHeight: 44)
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier("settings.palette.\(identifier).hex")
      if RaiunPaletteSelection.parseHex(value.wrappedValue) == nil {
        Text("Enter six hexadecimal digits, for example #006A68.")
          .font(.caption)
          .foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("settings.palette.\(identifier).error")
      }
    }
  }

  private func colorBinding(_ value: Binding<String>) -> Binding<Color> {
    Binding {
      RaiunAppPalette.color(RaiunPaletteSelection.parseHex(value.wrappedValue) ?? 0)
    } set: { color in
      // Native pickers can return extended or Display P3 colors. Convert before
      // rounding so the stored hexadecimal value always represents opaque sRGB.
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
        let converted = UIColor(color).cgColor.converted(
          to: space, intent: .relativeColorimetric, options: nil),
        let components = converted.components, components.count >= 3
      else { return }
      let channels = components.prefix(3).map { Int((min(1, max(0, $0)) * 255).rounded()) }
      value.wrappedValue = RaiunPaletteSelection.hex(
        (channels[0] << 16) | (channels[1] << 8) | channels[2])
    }
  }
}
