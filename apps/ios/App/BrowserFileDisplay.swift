import RaiunCore
import SwiftUI

enum BrowserFileLayout: String, CaseIterable {
  case list, condensed, tiles

  static let storageKey = "browserFileLayout"

  var next: Self {
    switch self {
    case .list: .condensed
    case .condensed: .tiles
    case .tiles: .list
    }
  }

  var title: LocalizedStringKey {
    switch self {
    case .list: "Detailed list"
    case .condensed: "Condensed list"
    case .tiles: "Grid view"
    }
  }

  var image: String {
    switch self {
    case .list: "list.bullet"
    case .condensed: "line.3.horizontal"
    case .tiles: "square.grid.2x2"
    }
  }
}

struct BrowserFileDisplay: Sendable {
  var showSize = true
  var showModified = true
  var showExtensions = true
  var showHidden = false

  func includes(_ item: CloudItem, matching query: String) -> Bool {
    includes(name: item.name, matching: query)
  }

  func includes(name: String, matching query: String = "") -> Bool {
    (showHidden || name.unicodeScalars.first != ".")
      && (query.isEmpty || name.localizedStandardContains(query))
  }

  func name(for item: CloudItem) -> String {
    name(item.name, isFolder: item.isFolder)
  }

  func name(_ original: String, isFolder: Bool) -> String {
    let scalars = original.unicodeScalars
    guard !showExtensions, !isFolder, scalars.first != ".",
      let dot = scalars.lastIndex(of: ".")
    else { return original }
    return String(scalars[..<dot])
  }
}

struct BrowserFileDisplayPreferences: DynamicProperty {
  @AppStorage(BrowserFileLayout.storageKey) var layout = BrowserFileLayout.list
  @AppStorage("browserShowFileSize") var showSize = BrowserFileDisplay().showSize
  @AppStorage("browserShowModifiedDate") var showModified = BrowserFileDisplay().showModified
  @AppStorage("browserShowFileExtensions") var showExtensions = BrowserFileDisplay().showExtensions
  @AppStorage("browserShowHiddenFiles") var showHidden = BrowserFileDisplay().showHidden

  var options: BrowserFileDisplay {
    BrowserFileDisplay(
      showSize: showSize, showModified: showModified, showExtensions: showExtensions,
      showHidden: showHidden)
  }
}

struct BrowserFileDisplaySettings: View {
  @Environment(\.raiunTheme) private var theme
  private var preferences = BrowserFileDisplayPreferences()
  @AppStorage(FileListAppearance.dividersKey)
  private var showFileRowDividers = FileListAppearance.dividersDefault

  var body: some View {
    Section {
      Picker(selection: preferences.$layout) {
        ForEach(BrowserFileLayout.allCases, id: \.self) { layout in
          Label(layout.title, systemImage: layout.image).tag(layout)
        }
      } label: {
        RaiunAppearanceRowLabel("File layout", icon: "list.bullet")
      }
      .accessibilityIdentifier("settings.file-display.layout")
      .raiunSettingsRowSurface()
      Toggle(isOn: preferences.$showSize) {
        RaiunAppearanceRowLabel("File size", icon: "internaldrive")
      }
      .accessibilityIdentifier("settings.file-display.size")
      .raiunSettingsRowSurface()
      Toggle(isOn: preferences.$showModified) {
        RaiunAppearanceRowLabel("Date modified", icon: "clock")
      }
      .accessibilityIdentifier("settings.file-display.modified")
      .raiunSettingsRowSurface()
      Toggle(isOn: preferences.$showExtensions) {
        RaiunAppearanceRowLabel("File extensions", icon: "textformat")
      }
      .accessibilityIdentifier("settings.file-display.extensions")
      .raiunSettingsRowSurface()
      Toggle(isOn: preferences.$showHidden) {
        RaiunAppearanceRowLabel("Hidden files", icon: "eye.slash")
      }
      .accessibilityIdentifier("settings.file-display.hidden")
      .raiunSettingsRowSurface()
      Toggle(isOn: $showFileRowDividers) {
        RaiunAppearanceRowLabel("File list dividers", icon: "minus")
          .settingsProbeGeometry("File row dividers label")
      }
      .accessibilityIdentifier("settings.file-row-dividers")
      .settingsProbeGeometry("File row dividers switch")
      .raiunSettingsRowSurface()
    } header: {
      Text("File list display")
        .font(.subheadline)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
        .textCase(nil)
    }
  }
}
