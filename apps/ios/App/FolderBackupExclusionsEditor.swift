import RaiunCore
import SwiftUI

struct FolderBackupExclusionDraft {
  struct Rule: Identifiable {
    let id = UUID()
    var pattern: String
  }

  private static let maximumRules = 100
  var rules: [Rule]

  init(patterns: String = "") {
    let initial = BackupExclusions.patternLines(patterns)
    rules = initial.isEmpty ? [Rule(pattern: "")] : initial.map { Rule(pattern: $0) }
  }

  private var raw: String { rules.map(\.pattern).joined(separator: "\n") }
  var exclusions: String { BackupExclusions.patternLines(raw).joined(separator: "\n") }
  var isValid: Bool { (try? BackupExclusions(patterns: raw)) != nil }
  var canAdd: Bool { rules.count < Self.maximumRules }

  mutating func add() -> UUID? {
    guard canAdd else { return nil }
    let empty = Rule(pattern: "")
    rules.append(empty)
    return empty.id
  }

  mutating func remove(_ id: UUID) {
    guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
    if rules.count == 1 {
      rules[0].pattern = ""
    } else {
      rules.remove(at: index)
    }
  }
}

struct FolderBackupExclusionFields: View {
  @Environment(\.raiunTheme) private var theme
  @Binding var draft: FolderBackupExclusionDraft
  let canEdit: @MainActor () -> Bool
  @FocusState private var focusedRuleID: UUID?

  var body: some View {
    ForEach($draft.rules) { $rule in
      HStack(spacing: 8) {
        TextField("Exclusion pattern", text: $rule.pattern)
          .font(.body.monospaced())
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .focused($focusedRuleID, equals: rule.id)
          .accessibilityLabel("Exclusion pattern")
          .accessibilityIdentifier("backup.exclusions.pattern.\(rule.id.uuidString)")
        Button("Remove exclusion rule", systemImage: "minus.circle", role: .destructive) {
          guard canEdit() else { return }
          draft.remove(rule.id)
          if focusedRuleID == rule.id { focusedRuleID = nil }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityIdentifier("backup.exclusions.remove.\(rule.id.uuidString)")
      }
    }
    Button("Add exclusion rule", systemImage: "plus") {
      guard canEdit() else { return }
      focusedRuleID = draft.add()
    }
    .disabled(!draft.canAdd)
    .accessibilityIdentifier("backup.exclusions.add")
    Text("Enter one pattern per line, such as *.tmp or Cache/.")
      .font(.caption).foregroundStyle(theme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
    if !draft.isValid {
      Text("Check the exclusion patterns.")
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

struct FolderBackupExclusionsEditor: View {
  @Environment(\.raiunTheme) private var theme
  let profile: FolderBackupProfile
  let canSave: @MainActor () -> Bool
  let save: @MainActor (String) throws -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var draft: FolderBackupExclusionDraft
  @State private var failure: String?
  private let initialExclusions: String

  init(
    profile: FolderBackupProfile, canSave: @escaping @MainActor () -> Bool,
    save: @escaping @MainActor (String) throws -> Void
  ) {
    self.profile = profile
    self.canSave = canSave
    self.save = save
    let initial = FolderBackupExclusionDraft(patterns: profile.exclusions)
    initialExclusions = initial.exclusions
    _draft = State(initialValue: initial)
  }

  private var changed: Bool {
    !draft.exclusions.utf8.elementsEqual(initialExclusions.utf8)
  }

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
          FolderBackupExclusionFields(draft: $draft, canEdit: canSave)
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
            .disabled(!canSave() || !draft.isValid || !changed)
            .accessibilityIdentifier("backup.exclusions.save")
        }
      }
      .onChange(of: draft.exclusions) { _, _ in failure = nil }
    }
  }

  private func submit() {
    guard canSave(), draft.isValid, changed else { return }
    do { try save(draft.exclusions) } catch {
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
