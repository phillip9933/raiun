#if RAIUN_VAULT_LINKED
  import RaiunCore
  import SwiftUI

  struct VaultRootRenameSetup: Identifiable {
    let id = UUID()
    let locator: EncryptedFolderLocator
  }

  struct VaultRootRenameView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var name = ""
    @State private var review: EncryptedFolderRootRename?
    @State private var status: Status?
    @State private var task: Task<Void, Never>?
    @AccessibilityFocusState private var reviewFocused: Bool
    @AccessibilityFocusState private var statusFocused: Bool

    let setup: VaultRootRenameSetup
    let rename: @MainActor (EncryptedFolderRootRename) async throws -> Void

    private enum Status: Equatable {
      case invalidName, unavailable, failed, uncertain

      var title: LocalizedStringKey {
        switch self {
        case .invalidName: "Enter a valid name."
        case .unavailable:
          "Raiun could not rule out saved vault data or unlock settings for this account. Rename is unavailable."
        case .failed:
          "The vault changed or access could not be verified. Reopen it before renaming."
        case .uncertain: "Raiun could not verify the rename. Check both names before trying again."
        }
      }
    }

    var body: some View {
      NavigationStack {
        Form {
          Section {
            LabeledContent("Current name", value: setup.locator.target.lastPathComponent)
            if let review {
              LabeledContent("New name", value: review.name)
                .accessibilityFocused($reviewFocused)
            } else {
              TextField("New name", text: $name)
                .accessibilityIdentifier("vault.root-rename.name")
            }
          }
          if let status {
            Section {
              Text(status.title)
                .accessibilityFocused($statusFocused)
            }
          }
          if status == nil || status == .invalidName { commands }
        }
        .navigationTitle("Rename encrypted folder")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button(task == nil && status != nil && status != .invalidName ? "Close" : "Cancel") {
              dismiss()
            }
            .disabled(task != nil)
          }
        }
        .interactiveDismissDisabled(task != nil)
        .scrollDismissesKeyboard(.interactively)
        .privacySensitive()
        .onChange(of: status) { _, value in
          if value != nil { statusFocused = true }
        }
        .onChange(of: scenePhase) { _, phase in
          if phase != .active {
            task?.cancel()
            dismiss()
          }
        }
        .onDisappear { task?.cancel() }
      }
    }

    private var commands: some View {
      Section {
        if task != nil {
          ProgressView("Renaming encrypted folder…")
        } else if let review {
          Button("Rename") { submit(review) }
            .accessibilityIdentifier("vault.root-rename.submit")
          Button("Edit") { self.review = nil }
        } else {
          Button("Review") {
            do {
              review = try EncryptedFolderRootRename(setup.locator, name: name)
              status = nil
              reviewFocused = true
            } catch {
              status = .invalidName
            }
          }
          .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      } footer: {
        if review != nil {
          Text(
            "Raiun adds a unique ending to the name. Another client can still change the folder while it is being renamed. Reopen the vault after the rename."
          )
        }
      }
    }

    private func submit(_ review: EncryptedFolderRootRename) {
      guard task == nil, scenePhase == .active else { return }
      task = Task { @MainActor in
        defer { task = nil }
        do {
          try await rename(review)
          try Task.checkCancellation()
          dismiss()
        } catch EncryptedFolderRootRenameError.outcomeUncertain {
          if !Task.isCancelled { status = .uncertain }
        } catch EncryptedFolderRootRenameError.unavailable {
          if !Task.isCancelled { status = .unavailable }
        } catch {
          if !Task.isCancelled { status = .failed }
        }
      }
    }
  }
#endif
