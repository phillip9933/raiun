import RaiunCore
import SwiftUI

@MainActor
struct ProjectSpaceEditSheet: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.raiunTheme) private var theme
  @State private var value: String
  @State private var isWorking = false
  @State private var isConfirming = false
  @State private var reviewedValue: String?
  @State private var completed = false
  @State private var uncertain = false
  @State private var message: LocalizedStringKey?
  @State private var editTask: Task<Void, Never>?
  let access: ProjectSpaceEditAccess

  init(access: ProjectSpaceEditAccess) {
    self.access = access
    if access.field == .quota {
      let total = access.space.presentation?.totalBytes ?? 0
      _value = State(initialValue: total > 0 ? Self.quotaNumber(total) : "")
    } else {
      _value = State(initialValue: access.field.value(in: access.space))
    }
  }

  private var available: Bool {
    scenePhase == .active && sceneID == access.scene && store.projectSpaceEditIsCurrent(access)
  }

  private var editingDescription: Bool { access.field == .description }

  private var editingQuota: Bool { access.field == .quota }

  private var title: LocalizedStringKey {
    if editingQuota { return "Edit storage limit" }
    return editingDescription ? "Edit description" : "Rename Space"
  }

  private var confirmationTitle: LocalizedStringKey {
    if editingQuota { return "Change project Space storage limit?" }
    return editingDescription ? "Update project Space description?" : "Rename project Space?"
  }

  private var controlPrefix: String {
    if editingQuota { return "project-space-quota" }
    return editingDescription ? "project-space-description" : "project-space-rename"
  }

  private var normalizedValue: String? {
    if editingQuota { return ProjectSpaceQuotaInput.bytes(from: value).map { String($0) } }
    return try? access.field.normalized(value)
  }

  private var changedMessage: LocalizedStringKey {
    if editingQuota { return "This Space changed. Refresh the list and reopen Edit storage limit." }
    return editingDescription
      ? "This Space changed. Refresh the list and reopen Edit description."
      : "This Space changed. Refresh the list and reopen Rename."
  }

  private var canReview: Bool {
    guard !isWorking, let normalizedValue else { return false }
    return !normalizedValue.utf8.elementsEqual(access.field.value(in: access.space).utf8)
  }

  var body: some View {
    NavigationStack {
      Form { formContent }
        .scrollContentBackground(.hidden)
        .background(theme.canvas)
        .privacySensitive()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .opaqueNavigationBarOnModernIOS()
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Close") {
              close()
              dismiss()
            }
            .accessibilityIdentifier("\(controlPrefix).close")
          }
          if available && !completed && !uncertain && message == nil {
            ToolbarItem(placement: .confirmationAction) {
              Button("Review") {
                guard let normalizedValue else { return }
                reviewedValue = normalizedValue
                isConfirming = true
              }
              .disabled(!canReview)
              .accessibilityIdentifier("\(controlPrefix).review")
            }
          }
        }
        .confirmationDialog(
          confirmationTitle, isPresented: $isConfirming, titleVisibility: .visible,
          presenting: reviewedValue
        ) { proposedValue in
          Button(
            confirmationButton(for: proposedValue), role: proposedValue.isEmpty ? .destructive : nil
          ) { submit(proposedValue) }
          .disabled(!available || isWorking)
          .accessibilityIdentifier("\(controlPrefix).confirm")
          Button("Cancel", role: .cancel) {}
        } message: { proposedValue in
          confirmationMessage(for: proposedValue)
            .fixedSize(horizontal: false, vertical: true)
        }
        .interactiveDismissDisabled(isWorking)
        .onChange(of: scenePhase) { _, phase in
          if phase != .active {
            close()
            dismiss()
          }
        }
        .onDisappear { close() }
    }
  }

  @ViewBuilder private var formContent: some View {
    if completed {
      Section {
        Text(
          editingQuota
            ? "Storage limit updated."
            : editingDescription ? "Description updated." : "Space renamed."
        )
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("\(controlPrefix).success")
      }
    } else if uncertain {
      Section {
        Text(
          editingDescription || editingQuota
            ? "Update result unknown. Refresh the Space list before trying again."
            : "Rename result unknown. Refresh the Space list before trying again."
        )
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("\(controlPrefix).uncertain")
      }
    } else if let message {
      Section {
        Text(message)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("\(controlPrefix).error")
      }
    } else if available {
      Section("Project Space") {
        if access.encryptedContext != nil {
          Text(
            "The server can read Space details. Don’t include the encryption password. Changes by another manager could be overwritten. Reopen the vault after saving."
          )
          .font(.footnote)
        }
        Text(verbatim: access.space.name)
          .fixedSize(horizontal: false, vertical: true)
        Text(verbatim: access.session.account.displayName)
          .fixedSize(horizontal: false, vertical: true)
        if editingQuota {
          quotaField
        } else if editingDescription {
          TextField("Description", text: $value, axis: .vertical)
            .lineLimit(1...4)
            .disabled(isWorking)
            .accessibilityIdentifier("\(controlPrefix).value")
          if normalizedValue == nil {
            Text("Enter a description of up to 512 characters on one line.")
              .font(.footnote)
              .foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
          }
        } else {
          TextField("New name", text: $value)
            .textInputAutocapitalization(.words)
            .autocorrectionDisabled()
            .disabled(isWorking)
            .accessibilityIdentifier("\(controlPrefix).name")
        }
      }
      if isWorking {
        Section {
          ProgressView(
            editingQuota
              ? "Updating storage limit…"
              : editingDescription ? "Updating description…" : "Renaming Space…"
          )
          .accessibilityIdentifier("\(controlPrefix).progress")
        }
      }
    } else {
      Section {
        Text(
          editingDescription || editingQuota
            ? changedMessage
            : "This project Space changed. Close this sheet, refresh the Space list, and open Rename again."
        )
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("\(controlPrefix).unavailable")
      }
    }
  }

  @ViewBuilder private var quotaField: some View {
    if let presentation = access.space.presentation, let total = presentation.totalBytes {
      LabeledContent("Current storage limit", value: Self.quotaLabel(total))
      if let used = presentation.reportedUsedBytes {
        LabeledContent(
          "Storage used", value: ByteCountFormatter.string(fromByteCount: used, countStyle: .binary)
        )
      }
    }
    TextField("Storage limit (GiB)", text: $value)
      .keyboardType(.decimalPad)
      .disabled(isWorking)
      .accessibilityIdentifier("\(controlPrefix).value")
    if normalizedValue == nil {
      Text("Enter a positive storage limit in GiB.")
        .font(.footnote)
        .foregroundStyle(theme.mutedText)
    }
    Text("Setting a limit below current usage can block writes.")
      .font(.footnote)
      .foregroundStyle(theme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
  }

  private static func quotaNumber(_ bytes: Int64) -> String {
    ProjectSpaceQuotaInput.gibibytes(for: bytes)
      .replacingOccurrences(of: ".", with: Locale.current.decimalSeparator ?? ".")
  }

  private static func quotaLabel(_ bytes: Int64) -> String {
    guard bytes > 0 else { return String(localized: "No limit") }
    return String(localized: "\(quotaNumber(bytes)) GiB")
  }

  private func confirmationButton(for proposedValue: String) -> LocalizedStringKey {
    if editingQuota { return "Save storage limit" }
    if !editingDescription { return "Rename Space" }
    return proposedValue.isEmpty ? "Clear description" : "Save description"
  }

  private func confirmationMessage(for proposedValue: String) -> Text {
    let space = access.space.name
    let account = access.session.account.displayName
    if editingQuota, let total = access.space.presentation?.totalBytes,
      let bytes = Int64(proposedValue)
    {
      let current = Self.quotaLabel(total)
      let newLimit = Self.quotaLabel(bytes)
      let review = String(
        localized:
          "Change the storage limit of \(space) from \(current) to \(newLimit) for \(account)?")
      if let used = access.space.presentation?.reportedUsedBytes, bytes < used {
        let warning = String(localized: "Setting a limit below current usage can block writes.")
        return Text(verbatim: review + "\n\n" + warning)
      }
      return Text(verbatim: review)
    }
    if !editingDescription { return Text("Rename \(space) to \(proposedValue) for \(account)?") }
    if proposedValue.isEmpty { return Text("Clear the description of \(space) for \(account)?") }
    return Text("Set the description of \(space) to \(proposedValue) for \(account)?")
  }

  private func submit(_ proposedValue: String) {
    guard available, !isWorking, let reviewedValue,
      proposedValue.utf8.elementsEqual(reviewedValue.utf8)
    else { return }
    isWorking = true
    message = nil
    editTask = Task {
      defer { isWorking = false }
      do {
        try await store.editProjectSpace(to: proposedValue, access: access)
        guard !Task.isCancelled else { return }
        completed = true
      } catch let error as ProjectSpaceRenameError where error == .outcomeUncertain {
        guard !Task.isCancelled else { return }
        uncertain = true
      } catch let error as ProjectSpaceRenameError where error == .changed {
        guard !Task.isCancelled else { return }
        message = changedMessage
      } catch let error as ProjectSpaceRenameError where error == .invalidName {
        guard !Task.isCancelled else { return }
        message = "Enter a valid Space name."
      } catch let error as ProjectSpaceRenameError where error == .invalidDescription {
        guard !Task.isCancelled else { return }
        message = "Enter a description of up to 512 characters on one line."
      } catch let error as ProjectSpaceRenameError where error == .invalidQuota {
        guard !Task.isCancelled else { return }
        message = "Enter a positive storage limit in GiB."
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled else { return }
        message =
          editingDescription || editingQuota
          ? "Update failed. Refresh the list and try again."
          : "Rename failed. Refresh the list and try again."
      }
    }
  }

  private func close() {
    access.close()
    isConfirming = false
    reviewedValue = nil
    editTask?.cancel()
  }
}
