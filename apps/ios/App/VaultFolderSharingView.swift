#if RAIUN_VAULT_LINKED
  import RaiunCore
  import SwiftUI

  struct VaultFolderSharingSetup: Identifiable, Sendable {
    let id = UUID()
    let locator: EncryptedFolderLocator
  }

  struct VaultFolderSharingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var rows: [ItemShareRow]?
    @State private var query = ""
    @State private var page: RecipientSearchPage?
    @State private var reviewed: ShareRecipient?
    @State private var selectedGrant: ItemShareRow?
    @State private var status: Status?
    @State private var task: Task<Void, Never>?
    @State private var needsRefresh = false
    @AccessibilityFocusState private var statusFocused: Bool

    let setup: VaultFolderSharingSetup
    let list: @MainActor () async throws -> [ItemShareRow]
    let search: @MainActor (String) async throws -> RecipientSearchPage
    let grant: @MainActor (ShareRecipient, RecipientSearchPage) async throws -> [ItemShareRow]
    let revoke: @MainActor (ItemShareRow) async throws -> [ItemShareRow]

    private enum Status: Equatable {
      case failed, uncertain

      var title: LocalizedStringKey {
        switch self {
        case .failed: "Raiun could not check sharing. Refresh before trying again."
        case .uncertain: "Raiun could not verify the sharing change. Refresh to check access."
        }
      }
    }

    var body: some View {
      NavigationStack {
        Form {
          Section {
            Text(verbatim: setup.locator.target.lastPathComponent)
            Text("Recipients need the vault password. Send it separately through a secure channel.")
              .foregroundStyle(.secondary)
          }
          if task != nil { ProgressView() }
          if let status {
            Section {
              Text(status.title)
                .accessibilityFocused($statusFocused)
            }
          }
          shares
          if rows != nil && !needsRefresh {
            people
          }
        }
        .navigationTitle("Share encrypted folder")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Close") { dismiss() }
              .disabled(task != nil)
          }
          ToolbarItem(placement: .primaryAction) {
            Button("Refresh") { refresh() }
              .disabled(task != nil)
          }
        }
        .interactiveDismissDisabled(task != nil)
        .privacySensitive()
        .scrollDismissesKeyboard(.interactively)
        .task { if rows == nil { refresh() } }
        .onChange(of: query) { _, _ in
          page = nil
          reviewed = nil
        }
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
        .confirmationDialog(
          "Revoke access?",
          isPresented: Binding(
            get: { selectedGrant != nil },
            set: { if !$0 { selectedGrant = nil } }
          ), titleVisibility: .visible, presenting: selectedGrant
        ) { row in
          Button("Revoke", role: .destructive) {
            perform(mutation: true) {
              let refreshed = try await revoke(row)
              try Task.checkCancellation()
              rows = refreshed
            }
          }
          Button("Cancel", role: .cancel) {}
        } message: { row in
          if let name = row.displayName ?? row.recipientID { Text(verbatim: name) }
        }
      }
    }

    private var shares: some View {
      Section("People with access") {
        if let rows, rows.isEmpty {
          Text("No internal users have a direct share.")
        } else if let rows {
          ForEach(rows, id: \.key) { row in
            VStack(alignment: .leading, spacing: 4) {
              Text(verbatim: row.displayName ?? row.recipientID ?? "")
              if let id = row.recipientID, row.displayName != id {
                Text(verbatim: id).font(.footnote).foregroundStyle(.secondary)
              }
              if row.permissions == .recognizedBits(1) {
                Text("Can view and download").font(.footnote)
              }
              Button("Revoke", role: .destructive) { selectedGrant = row }
                .disabled(task != nil || needsRefresh)
            }
          }
        }
      }
    }

    private var people: some View {
      Section("Add a person") {
        if let page, let reviewed {
          Text(verbatim: reviewed.label)
          if reviewed.label != reviewed.id {
            Text(verbatim: reviewed.id).font(.footnote).foregroundStyle(.secondary)
          }
          Text("Can view and download")
          Button("Grant access") {
            perform(mutation: true) {
              let refreshed = try await grant(reviewed, page)
              try Task.checkCancellation()
              rows = refreshed
            }
          }
          .disabled(task != nil)
          .accessibilityIdentifier("vault.folder-share.grant")
          Button("Choose someone else") { self.reviewed = nil }
            .disabled(task != nil)
        } else {
          TextField("Search users", text: $query)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(task != nil)
            .accessibilityIdentifier("vault.folder-share.query")
          Button("Search") {
            let requested = query
            perform {
              let found = try await search(requested)
              try Task.checkCancellation()
              page = found
            }
          }
          .disabled(
            task != nil || query.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count < 2)
          if let page {
            if page.recipients.isEmpty { Text("No matching internal users.") }
            ForEach(page.recipients, id: \.key) { result in
              Button {
                reviewed = result
              } label: {
                VStack(alignment: .leading, spacing: 4) {
                  Text(verbatim: result.label)
                  if result.label != result.id {
                    Text(verbatim: result.id).font(.footnote).foregroundStyle(.secondary)
                  }
                }
              }
              .disabled(task != nil)
            }
          }
        }
      }
    }

    private func refresh() {
      perform {
        let refreshed = try await list()
        try Task.checkCancellation()
        rows = refreshed
        needsRefresh = false
        page = nil
        reviewed = nil
      }
    }

    private func perform(
      mutation: Bool = false, _ action: @escaping @MainActor () async throws -> Void
    ) {
      guard task == nil, scenePhase == .active, !mutation || !needsRefresh else { return }
      status = nil
      task = Task { @MainActor in
        defer { task = nil }
        do {
          try await action()
          try Task.checkCancellation()
          if mutation {
            page = nil
            reviewed = nil
          }
        } catch {
          guard !Task.isCancelled else { return }
          status = (error as? InternalShareError) == .outcomeUncertain ? .uncertain : .failed
          needsRefresh = true
          page = nil
          reviewed = nil
        }
      }
    }

    private func withdraw() {
      task?.cancel()
      rows = nil
      page = nil
      reviewed = nil
      selectedGrant = nil
      query = ""
    }
  }
#endif
