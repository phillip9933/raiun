import RaiunCore
import SwiftUI

struct FolderBackupExclusionsEditor: View {
  @Environment(\.raiunTheme) private var theme
  let profile: FolderBackupProfile
  let canSave: @MainActor () -> Bool
  let save: @MainActor (String) throws -> Void
  @Environment(\.dismiss) private var dismiss
  @FocusState private var focusedRuleID: UUID?
  @State private var rules: [Rule]
  @State private var failure: String?

  private struct Rule: Identifiable {
    let id: UUID
    var pattern: String

    init(id: UUID = UUID(), pattern: String = "") {
      self.id = id
      self.pattern = pattern
    }
  }

  private static let maximumRules = 100

  init(
    profile: FolderBackupProfile, canSave: @escaping @MainActor () -> Bool,
    save: @escaping @MainActor (String) throws -> Void
  ) {
    self.profile = profile
    self.canSave = canSave
    self.save = save
    let initial = BackupExclusions.patternLines(profile.exclusions)
    _rules = State(initialValue: initial.isEmpty ? [Rule()] : initial.map { Rule(pattern: $0) })
  }

  private var rawDraft: String { rules.map(\.pattern).joined(separator: "\n") }

  private var exclusions: String {
    BackupExclusions.patternLines(rawDraft).joined(separator: "\n")
  }

  private var valid: Bool { (try? BackupExclusions(patterns: rawDraft)) != nil }
  private var changed: Bool {
    !exclusions.utf8.elementsEqual(
      BackupExclusions.patternLines(profile.exclusions).joined(separator: "\n").utf8)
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
          ForEach($rules) { $rule in
            HStack(spacing: 8) {
              TextField("Exclusion pattern", text: $rule.pattern)
                .font(.body.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedRuleID, equals: rule.id)
                .accessibilityLabel("Exclusion pattern")
                .accessibilityIdentifier("backup.exclusions.pattern.\(rule.id.uuidString)")
              Button("Remove exclusion rule", systemImage: "minus.circle", role: .destructive) {
                removeRule(rule.id)
              }
              .labelStyle(.iconOnly)
              .buttonStyle(.borderless)
              .frame(minWidth: 44, minHeight: 44)
              .accessibilityIdentifier("backup.exclusions.remove.\(rule.id.uuidString)")
            }
          }
          Button("Add exclusion rule", systemImage: "plus", action: addRule)
            .disabled(rules.count >= Self.maximumRules)
            .accessibilityIdentifier("backup.exclusions.add")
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

  private func addRule() {
    guard canSave(), rules.count < Self.maximumRules else { return }
    let rule = Rule()
    rules.append(rule)
    focusedRuleID = rule.id
    failure = nil
  }

  private func removeRule(_ id: UUID) {
    guard canSave(), let index = rules.firstIndex(where: { $0.id == id }) else { return }
    if rules.count == 1 {
      rules[0].pattern = ""
    } else {
      rules.remove(at: index)
    }
    if focusedRuleID == id { focusedRuleID = nil }
    failure = nil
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
