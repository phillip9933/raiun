#if RAIUN_VAULT_LINKED
  import RaiunCore
  import SwiftUI

  struct VaultRootCreationSetup: Identifiable, Sendable {
    let id = UUID()
    let accountName: String
    let server: URL
    let destination: EncryptedRootCreationProposal.Destination

    var isFolder: Bool {
      if case .folder = destination { return true }
      return false
    }

    var folderLocation: String? {
      guard case .folder(let space, let parent, _) = destination else { return nil }
      let names = parent.pathComponents.dropFirst(space.davRoot.pathComponents.count)
      return ([space.name] + names).joined(separator: " / ")
    }
  }

  struct VaultRootCreationView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var name = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var proposal: EncryptedRootCreationProposal?
    @State private var status: Status?
    @State private var task: Task<Void, Never>?
    @AccessibilityFocusState private var reviewFocused: Bool
    @AccessibilityFocusState private var statusFocused: Bool

    let setup: VaultRootCreationSetup
    let create:
      @MainActor (
        EncryptedRootCreationProposal, VaultPasswordBuffer
      ) async throws -> Void
    let completed: @MainActor () -> Void

    private enum Status: Equatable {
      case invalidName, unsuccessful, occupied, unsupported, uncertain

      var text: LocalizedStringKey {
        switch self {
        case .invalidName: "Enter a valid name."
        case .unsuccessful: "Raiun could not verify access or complete the setup."
        case .occupied: "A location with this name already exists."
        case .unsupported: "This server did not confirm OpenCloud support."
        case .uncertain:
          "Raiun could not verify creation. Check the named location before trying again."
        }
      }
    }

    var body: some View {
      NavigationStack {
        Form {
          Section {
            LabeledContent("Account", value: setup.accountName)
            LabeledContent("Server", value: setup.server.absoluteString)
            if let location = setup.folderLocation {
              LabeledContent("Destination", value: location)
            }
          }
          if let proposal {
            review(proposal)
          } else {
            fields
          }
          if let status {
            Section {
              Text(status.text)
                .accessibilityFocused($statusFocused)
            }
            .accessibilityIdentifier("vault.root-create.status")
          }
        }
        .navigationTitle(setup.isFolder ? "New encrypted folder" : "New encrypted Space")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            if status == .uncertain {
              Button("Close") { dismiss() }
            } else {
              Button("Cancel") { dismiss() }
                .disabled(task != nil)
            }
          }
        }
        .interactiveDismissDisabled(task != nil)
        .privacySensitive()
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: status) { _, value in
          if value != nil { statusFocused = true }
        }
        .onChange(of: scenePhase) { _, phase in
          if phase != .active {
            withdraw()
            dismiss()
          }
        }
        .onDisappear(perform: withdraw)
      }
    }

    private var fields: some View {
      Section {
        TextField("Name", text: $name)
          .textContentType(nil)
          .accessibilityIdentifier("vault.root-create.name")
        SecureField("Vault password", text: $password)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .accessibilityIdentifier("vault.root-create.password")
        SecureField("Confirm vault password", text: $confirmation)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .accessibilityIdentifier("vault.root-create.confirm")
        if !confirmation.isEmpty && !passwordMatches {
          Text("Passwords do not match.")
        }
        Button("Review") {
          do {
            proposal = try EncryptedRootCreationProposal(name: name, destination: setup.destination)
            confirmation.removeAll(keepingCapacity: false)
            status = nil
            reviewFocused = true
          } catch {
            status = .invalidName
          }
        }
        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !passwordMatches)
      } footer: {
        Text("Keep your vault password safe. Raiun cannot recover it for you.")
      }
    }

    private func review(_ proposal: EncryptedRootCreationProposal) -> some View {
      Section {
        LabeledContent("Name", value: proposal.name)
          .accessibilityFocused($reviewFocused)
        if status != .uncertain {
          if task != nil {
            ProgressView("Creating encrypted location…")
          } else {
            Button("Create") { submit(proposal) }
              .disabled(password.isEmpty)
              .accessibilityIdentifier("vault.root-create.submit")
            Button("Edit") {
              self.proposal = nil
              status = nil
              clearPasswords()
            }
          }
        }
      } footer: {
        if setup.isFolder {
          Text(
            "Raiun adds a unique ending to the folder name. Other clients may see the new folder before setup finishes."
          )
        } else {
          Text("Other clients may see the new Space before setup finishes.")
        }
      }
    }

    private var passwordMatches: Bool {
      (1...4_096).contains(password.utf8.count)
        && password.utf8.elementsEqual(confirmation.utf8)
    }

    private func submit(_ proposal: EncryptedRootCreationProposal) {
      guard task == nil, scenePhase == .active, !password.isEmpty else { return }
      let secret = VaultPasswordBuffer(password)
      clearPasswords()
      status = nil
      task = Task { @MainActor in
        defer {
          secret.wipe()
          task = nil
        }
        do {
          try await create(proposal, secret)
          try Task.checkCancellation()
          completed()
          dismiss()
        } catch EncryptedRootCreationError.outcomeUncertain {
          if !Task.isCancelled { status = .uncertain }
        } catch EncryptedRootCreationError.occupied {
          if !Task.isCancelled { status = .occupied }
        } catch EncryptedRootCreationError.unsupportedServer {
          if !Task.isCancelled { status = .unsupported }
        } catch {
          if !Task.isCancelled { status = .unsuccessful }
        }
      }
    }

    private func clearPasswords() {
      password.removeAll(keepingCapacity: false)
      confirmation.removeAll(keepingCapacity: false)
    }

    private func withdraw() {
      task?.cancel()
      clearPasswords()
    }
  }
#endif
