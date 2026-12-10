import RaiunCore
import SwiftUI

@MainActor
struct ProjectSpaceRenameSheet: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.raiunTheme) private var theme
  @State private var name: String
  @State private var isWorking = false
  @State private var isConfirming = false
  @State private var reviewedName: String?
  @State private var completed = false
  @State private var uncertain = false
  @State private var message: LocalizedStringKey?
  @State private var renameTask: Task<Void, Never>?
  let access: ProjectSpaceRenameAccess

  init(access: ProjectSpaceRenameAccess) {
    self.access = access
    _name = State(initialValue: access.space.name)
  }

  private var available: Bool {
    scenePhase == .active && sceneID == access.scene && store.projectSpaceRenameIsCurrent(access)
  }

  private var normalizedName: String {
    (try? ProjectSpaceCreationClient.normalizedName(name)) ?? ""
  }

  var body: some View {
    NavigationStack {
      Form {
        if completed {
          Section {
            Text("Space renamed.")
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("project-space-rename.success")
          }
        } else if uncertain {
          Section {
            Text("Rename result unknown. Refresh the Space list before trying again.")
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("project-space-rename.uncertain")
          }
        } else if let message {
          Section {
            Text(message)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("project-space-rename.error")
          }
        } else if available {
          Section("Project Space") {
            Text(verbatim: access.space.name)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: access.session.account.displayName)
              .fixedSize(horizontal: false, vertical: true)
            TextField("New name", text: $name)
              .textInputAutocapitalization(.words)
              .autocorrectionDisabled()
              .disabled(isWorking)
              .accessibilityIdentifier("project-space-rename.name")
          }
          if isWorking {
            Section {
              ProgressView("Renaming Space…")
                .accessibilityIdentifier("project-space-rename.progress")
            }
          }
        } else {
          Section {
            Text(
              "This project Space changed. Close this sheet, refresh the Space list, and open Rename again."
            )
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("project-space-rename.unavailable")
          }
        }
      }
      .scrollContentBackground(.hidden)
      .background(theme.canvas)
      .privacySensitive()
      .navigationTitle("Rename Space")
      .navigationBarTitleDisplayMode(.inline)
      .opaqueNavigationBarOnModernIOS()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") {
            close()
            dismiss()
          }
          .accessibilityIdentifier("project-space-rename.close")
        }
        if available && !completed && !uncertain && message == nil {
          ToolbarItem(placement: .confirmationAction) {
            Button("Review") {
              reviewedName = normalizedName
              isConfirming = true
            }
            .disabled(isWorking || normalizedName.isEmpty || normalizedName == access.space.name)
            .accessibilityIdentifier("project-space-rename.review")
          }
        }
      }
      .confirmationDialog(
        "Rename project Space?", isPresented: $isConfirming, titleVisibility: .visible,
        presenting: reviewedName
      ) { proposedName in
        Button("Rename Space") { submit(proposedName) }
          .disabled(!available || isWorking)
          .accessibilityIdentifier("project-space-rename.confirm")
        Button("Cancel", role: .cancel) {}
      } message: { proposedName in
        Text(
          "Rename \(access.space.name) to \(proposedName) for \(access.session.account.displayName)?"
        )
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

  private func submit(_ proposedName: String) {
    guard available, !isWorking, proposedName == reviewedName, !proposedName.isEmpty else { return }
    isWorking = true
    message = nil
    renameTask = Task {
      defer { isWorking = false }
      do {
        try await store.renameProjectSpace(to: proposedName, access: access)
        guard !Task.isCancelled else { return }
        completed = true
      } catch let error as ProjectSpaceRenameError where error == .outcomeUncertain {
        guard !Task.isCancelled else { return }
        uncertain = true
      } catch let error as ProjectSpaceRenameError where error == .changed {
        guard !Task.isCancelled else { return }
        message = "This Space changed. Refresh the list and reopen Rename."
      } catch let error as ProjectSpaceRenameError where error == .invalidName {
        guard !Task.isCancelled else { return }
        message = "Enter a valid Space name."
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled else { return }
        message = "Rename failed. Refresh the list and try again."
      }
    }
  }

  private func close() {
    access.close()
    isConfirming = false
    reviewedName = nil
    renameTask?.cancel()
  }
}
