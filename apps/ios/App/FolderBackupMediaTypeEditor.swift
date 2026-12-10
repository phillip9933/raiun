import RaiunCore
import SwiftUI

struct FolderBackupMediaTypePicker: View {
  @Binding var selection: FolderBackupMediaType

  var body: some View {
    Picker("Files to back up", selection: $selection) {
      ForEach(FolderBackupMediaType.allCases, id: \.self) { type in
        Text(type.title).tag(type)
      }
    }
    .accessibilityIdentifier("backup.media-type.picker")
    Text("Uses file type information from Files. Unknown types are included only with All files.")
      .font(.caption).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }
}

struct FolderBackupMediaTypeEditor: View {
  let profile: FolderBackupProfile
  let canSave: @MainActor () -> Bool
  let save: @MainActor (FolderBackupMediaType) throws -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var selection: FolderBackupMediaType
  @State private var failure: String?

  init(
    profile: FolderBackupProfile, canSave: @escaping @MainActor () -> Bool,
    save: @escaping @MainActor (FolderBackupMediaType) throws -> Void
  ) {
    self.profile = profile
    self.canSave = canSave
    self.save = save
    _selection = State(initialValue: profile.mediaType)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section("Destination") {
          Text(verbatim: profile.name).font(.headline)
          Text(verbatim: profile.space.name)
          Text(verbatim: profile.destination.lastPathComponent).font(.caption)
        }
        Section {
          FolderBackupMediaTypePicker(selection: $selection)
          if let failure { Text(verbatim: failure).fixedSize(horizontal: false, vertical: true) }
        }
        .disabled(!canSave())
      }
      .navigationTitle("Files to back up")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save profile") {
            guard canSave(), selection != profile.mediaType else { return }
            do { try save(selection) } catch {
              if let error = error as? FolderBackupProfileError {
                failure = error.localizedDescription
              } else if let error = error as? FolderBackupRunError {
                failure = error.localizedDescription
              } else {
                failure = FolderBackupProfileError.storage.localizedDescription
              }
            }
          }
          .disabled(!canSave() || selection == profile.mediaType)
          .accessibilityIdentifier("backup.media-type.save")
        }
      }
    }
  }
}

extension FolderBackupMediaType {
  var title: LocalizedStringKey {
    switch self {
    case .photos: "Photos"
    case .videos: "Videos"
    case .allFiles: "All files"
    }
  }
}
