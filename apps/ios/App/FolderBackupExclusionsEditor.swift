import RaiunCore
import SwiftUI

struct FolderBackupExclusionsEditor: View {
  @Environment(\.raiunTheme) private var theme
  let profile: FolderBackupProfile
  let canSave: @MainActor () -> Bool
  let save: @MainActor (String) throws -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var exclusions: String
  @State private var failure: String?

  init(
    profile: FolderBackupProfile, canSave: @escaping @MainActor () -> Bool,
    save: @escaping @MainActor (String) throws -> Void
  ) {
    self.profile = profile
    self.canSave = canSave
    self.save = save
    _exclusions = State(initialValue: profile.exclusions)
  }

  private var valid: Bool { (try? BackupExclusions(patterns: exclusions)) != nil }
  private var changed: Bool { !exclusions.utf8.elementsEqual(profile.exclusions.utf8) }

  var body: some View {
    NavigationStack {
      Form {
        Section("Destination") {
          Text(verbatim: profile.name).font(.headline)
          Text(verbatim: profile.space.name)
          Text(verbatim: profile.destination.lastPathComponent)
            .font(.caption).foregroundStyle(theme.mutedText)
        }
        Section("Exclusions") {
          TextEditor(text: $exclusions)
            .font(.body.monospaced())
            .accessibilityLabel("Exclusions")
            .accessibilityIdentifier("backup.exclusions.patterns")
            .frame(minHeight: 88)
          Text("Enter one pattern per line, such as *.tmp or Cache/.")
            .font(.caption).foregroundStyle(theme.mutedText)
          if !valid {
            Text("Check the exclusion patterns.")
              .fixedSize(horizontal: false, vertical: true)
          }
          if let failure { Text(verbatim: failure).fixedSize(horizontal: false, vertical: true) }
        }
        .disabled(!canSave())
      }
      .navigationTitle("Edit exclusions")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save profile") { submit() }
            .disabled(!canSave() || !valid || !changed)
            .accessibilityIdentifier("backup.exclusions.save")
        }
      }
    }
  }

  private func submit() {
    guard canSave(), valid, changed else { return }
    do { try save(exclusions) } catch {
      if let error = error as? FolderBackupProfileError {
        failure = error.localizedDescription
      } else if let error = error as? FolderBackupRunError {
        failure = error.localizedDescription
      } else if error as? BackupPlanningError == .invalidRules {
        failure = String(localized: "Check the exclusion patterns.")
      } else {
        failure = FolderBackupProfileError.storage.localizedDescription
      }
    }
  }
}
