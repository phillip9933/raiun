import Foundation
import SwiftUI

struct BrowserToolbarScope: Equatable {
  let generation: UUID
  let accessEpoch: UUID
  let scene: AppLockSceneState.ID?
  let sceneRevision: UUID?
  let account: Data
  let server: Data
  let space: Data?
  let spaceRoot: Data?
  let spaceRootID: Data?
  let folder: Data?
  let folderID: Data?
}

struct BrowserToolbarPresentation: Equatable {
  enum Kind: Equatable {
    case history, add

    var title: LocalizedStringKey { self == .history ? "View and history" : "Add" }
    var panelID: String { self == .history ? "files.view-history.actions" : "files.add.actions" }
    var closeID: String { self == .history ? "files.view-history.close" : "files.add.close" }
  }

  let kind: Kind
  let scope: BrowserToolbarScope
}

struct BrowserToolbarButtonStyle: ButtonStyle {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .contentShape(Rectangle())
      .foregroundStyle(isEnabled ? theme.accent : theme.mutedText)
      .opacity(configuration.isPressed ? 0.6 : 1)
  }
}
