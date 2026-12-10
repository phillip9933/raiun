import RaiunCore
import SwiftUI

struct BrowserFileDisplay {
  var showSize = true
  var showModified = true
  var showExtensions = true
  var showHidden = false

  func includes(_ item: CloudItem, matching query: String) -> Bool {
    (showHidden || item.name.unicodeScalars.first != ".")
      && (query.isEmpty || item.name.localizedStandardContains(query))
  }

  func name(for item: CloudItem) -> String {
    let scalars = item.name.unicodeScalars
    guard !showExtensions, !item.isFolder, scalars.first != ".",
      let dot = scalars.lastIndex(of: ".")
    else { return item.name }
    return String(scalars[..<dot])
  }
}

struct BrowserFileDisplayPreferences: DynamicProperty {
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
    Form {
      Toggle(isOn: preferences.$showSize) {
        Text("File size").fixedSize(horizontal: false, vertical: true)
      }
      .accessibilityIdentifier("settings.file-display.size")
      Toggle(isOn: preferences.$showModified) {
        Text("Date modified").fixedSize(horizontal: false, vertical: true)
      }
      .accessibilityIdentifier("settings.file-display.modified")
      Toggle(isOn: preferences.$showExtensions) {
        Text("File extensions").fixedSize(horizontal: false, vertical: true)
      }
      .accessibilityIdentifier("settings.file-display.extensions")
      Toggle(isOn: preferences.$showHidden) {
        Text("Hidden files").fixedSize(horizontal: false, vertical: true)
      }
      .accessibilityIdentifier("settings.file-display.hidden")
      Toggle(isOn: $showFileRowDividers) {
        Text("File list dividers")
          .fixedSize(horizontal: false, vertical: true)
          .settingsProbeGeometry("File row dividers label")
      }
      .accessibilityIdentifier("settings.file-row-dividers")
      .settingsProbeGeometry("File row dividers switch")
    }
    .scrollContentBackground(.hidden)
    .background(theme.canvas)
    .navigationTitle("File list display")
  }
}
