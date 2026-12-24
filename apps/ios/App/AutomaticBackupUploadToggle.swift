import SwiftUI

struct AutomaticBackupUploadToggle: View {
  @Environment(\.raiunTheme) private var theme
  @Binding var enabled: Bool
  @Binding var folderCreationEnabled: Bool
  let canToggle: Bool
  let canToggleFolderCreation: Bool
  let identifier: String

  var body: some View {
    Toggle("Upload backups automatically", isOn: $enabled)
      .disabled(!canToggle)
      .accessibilityIdentifier(identifier)
    Text(
      "Raiun adds a random suffix to avoid name conflicts and shows the original name in Transfers. The server can’t guarantee overwrite protection. Unconfirmed uploads aren’t retried."
    )
    .font(.caption)
    .foregroundStyle(theme.mutedText)
    if enabled {
      Toggle("Create missing backup folders", isOn: $folderCreationEnabled)
        .disabled(!canToggleFolderCreation)
        .accessibilityIdentifier("\(identifier).create-folders")
      Text(
        "Allows scheduled uploads to create missing date folders and subfolders within this backup destination. The server can’t guarantee the parent stays the same during folder creation. If Raiun can’t confirm the result, it stops for review and won’t retry automatically."
      )
      .font(.caption)
      .foregroundStyle(theme.mutedText)
      if !folderCreationEnabled {
        Text("With this off, scheduled uploads use existing folders only.")
          .font(.caption)
          .foregroundStyle(theme.mutedText)
      }
    }
    Text("With App Lock off, iOS may also run automatic backups in the background.")
      .font(.caption)
      .foregroundStyle(theme.mutedText)
  }
}
