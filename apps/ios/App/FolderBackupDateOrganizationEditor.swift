import RaiunCore
import SwiftUI

struct FolderBackupDateOrganizationPicker: View {
  @Binding var selection: String
  let timeZoneIdentifier: String
  @State private var choice: String
  @State private var customPattern: String

  private static let customChoice = "CUSTOM"
  private static let reservedCustomValues: Set<String> = ["NONE", "YEAR_MONTH"]
  private static let defaultCustomPattern = "[YYYY]/[MM]/[DD]"
  private static let presets: Set<String> = [
    "NONE", "YEAR_MONTH", "[YYYY]/[MM]/[DD]", "[YYYY]-[MM]-[DD]",
  ]

  init(selection: Binding<String>, timeZoneIdentifier: String = TimeZone.current.identifier) {
    _selection = selection
    self.timeZoneIdentifier = timeZoneIdentifier
    let value = selection.wrappedValue
    _choice = State(initialValue: Self.presets.contains(value) ? value : Self.customChoice)
    _customPattern = State(
      initialValue: Self.presets.contains(value) ? Self.defaultCustomPattern : value)
  }

  private var isCustom: Bool { choice == Self.customChoice }

  private var preview: String? {
    guard isCustom,
      let plan = Self.customPlan(customPattern, timeZoneIdentifier: timeZoneIdentifier)
    else { return nil }
    return plan.parentSegments.joined(separator: "/")
  }

  var body: some View {
    Picker("Date folders", selection: $choice) {
      Text("Keep folder structure").tag("NONE")
      Text("Year and month").tag("YEAR_MONTH")
      Text("Year, month and day").tag("[YYYY]/[MM]/[DD]")
      Text("Date (YYYY-MM-DD)").tag("[YYYY]-[MM]-[DD]")
      Text("Custom pattern").tag(Self.customChoice)
    }
    .onChange(of: choice) { _, value in
      selection =
        value == Self.customChoice
        ? Self.customSelectionValue(customPattern) : value
    }

    if isCustom {
      TextField("Date folder pattern", text: $customPattern)
        .font(.body.monospaced())
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .accessibilityIdentifier("backup.date-organization.pattern")
        .onChange(of: customPattern) { _, value in
          if isCustom { selection = Self.customSelectionValue(value) }
        }
      Text("Use tokens such as [YYYY], [MM] and [DD].")
        .font(.caption).foregroundStyle(.secondary)
      if let preview {
        Text("Example: \(preview)")
          .font(.caption).foregroundStyle(.secondary)
          .accessibilityIdentifier("backup.date-organization.preview")
      } else {
        Text("Enter a valid date folder pattern.")
          .font(.caption).foregroundStyle(.red)
      }
    }
  }

  static func isValid(_ value: String, timeZoneIdentifier: String) -> Bool {
    if presets.contains(value) { return true }
    return customPlan(value, timeZoneIdentifier: timeZoneIdentifier) != nil
  }

  private static func customSelectionValue(_ value: String) -> String {
    reservedCustomValues.contains(value) ? "" : value
  }

  private static func customPlan(
    _ value: String, timeZoneIdentifier: String
  ) -> BackupPlannedFile? {
    guard !reservedCustomValues.contains(value) else { return nil }
    return plan(value, timeZoneIdentifier: timeZoneIdentifier)
  }

  private static func plan(
    _ value: String, timeZoneIdentifier: String
  ) -> BackupPlannedFile? {
    guard value.utf16.count <= 128, let timeZone = TimeZone(identifier: timeZoneIdentifier) else {
      return nil
    }
    return try? BackupDestinationPlanner.plan(
      destinationPath: "/", relativeParent: "", filename: "file",
      dateOrganization: value, epochMilliseconds: 1_767_225_600_000,
      timeZone: timeZone)
  }

  static func label(for value: String) -> LocalizedStringKey {
    switch value {
    case "NONE": "Keep folder structure"
    case "YEAR_MONTH": "Year and month"
    case "[YYYY]/[MM]/[DD]": "Year, month and day"
    case "[YYYY]-[MM]-[DD]": "Date (YYYY-MM-DD)"
    default: "Custom pattern"
    }
  }
}

struct FolderBackupDateOrganizationEditor: View {
  let profile: FolderBackupProfile
  let canSave: @MainActor () -> Bool
  let save: @MainActor (String) throws -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var selection: String
  @State private var failure: String?

  init(
    profile: FolderBackupProfile, canSave: @escaping @MainActor () -> Bool,
    save: @escaping @MainActor (String) throws -> Void
  ) {
    self.profile = profile
    self.canSave = canSave
    self.save = save
    _selection = State(initialValue: profile.dateOrganization)
  }

  private var valid: Bool {
    FolderBackupDateOrganizationPicker.isValid(
      selection, timeZoneIdentifier: profile.timeZoneIdentifier)
  }

  private var changed: Bool {
    !selection.utf8.elementsEqual(profile.dateOrganization.utf8)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section("Destination") {
          Text(verbatim: profile.name).font(.headline)
          Text(verbatim: profile.space.name)
          Text(verbatim: profile.destination.lastPathComponent)
            .font(.caption).foregroundStyle(.secondary)
        }
        Section("Organization") {
          FolderBackupDateOrganizationPicker(
            selection: $selection, timeZoneIdentifier: profile.timeZoneIdentifier)
          if let failure { Text(verbatim: failure).fixedSize(horizontal: false, vertical: true) }
        }
        .disabled(!canSave())
      }
      .navigationTitle("Date folders")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save profile") { submit() }
            .disabled(!canSave() || !valid || !changed)
            .accessibilityIdentifier("backup.date-organization.save")
        }
      }
    }
  }

  private func submit() {
    guard canSave(), valid, changed else { return }
    do { try save(selection) } catch {
      if error as? BackupPlanningError == .invalidDateTemplate {
        failure = String(localized: "Enter a valid date folder pattern.")
      } else {
        failure =
          (error as? FolderBackupProfileError)?.localizedDescription
          ?? FolderBackupProfileError.storage.localizedDescription
      }
    }
  }
}
