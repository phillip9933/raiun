import RaiunCore
import SwiftUI

/// Treat pasted addresses as identifiers only. Lookup uses the selected account's
/// ordinary DAV entry and never navigates to, or authenticates against, the paste.
struct BrowserOpenPermanentLink: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var phase
  let scope: BrowserToolbarScope
  let isCurrent: @MainActor () -> Bool
  let close: @MainActor () -> Void
  let open: @MainActor (CloudItem) -> Void
  @State private var input = ""
  @State private var ticket: UUID?
  @State private var failed = false
  @FocusState private var focused: Bool

  private var canOpen: Bool {
    ticket == nil && input.utf16.count <= 4_096
      && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    VStack {
      HStack {
        Text("Open permanent link").font(.headline).accessibilityAddTraits(.isHeader)
        Spacer()
        Button("Cancel", role: .cancel) {
          clear()
          close()
        }.frame(minHeight: 44)
      }.padding(.horizontal)
      Form {
        Section {
          TextField(
            "Permanent link",
            text: Binding(
              get: { input },
              set: { value in
                guard ticket == nil else { return }
                input = String(decoding: value.utf16.prefix(4_097), as: UTF16.self)
                failed = value.utf16.count > 4_096
              })
          )
          .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
          .focused($focused).disabled(ticket != nil)
          .submitLabel(.go).onSubmit(submit)
          if failed {
            Text("Could not verify this link. Check the account and open the containing folder.")
          }
          if ticket != nil {
            ProgressView("Checking the file’s location…")
          } else {
            Button("Open permanent link", action: submit).disabled(!canOpen)
          }
        } footer: {
          Text("Paste a link to a file or folder listed in this folder.")
        }
        .raiunSettingsRowSurface()
      }
      .scrollContentBackground(.hidden)
    }
    .background { RaiunMenuBackground() }
    .privacySensitive()
    .task(id: ticket) {
      guard let id = ticket, phase == .active, isCurrent(), let account = store.selectedAccount
      else { return }
      let text = input
      defer { if ticket == id { ticket = nil } }
      do {
        let item = try PermanentFileLinkClient.candidate(
          for: text, server: account.server, items: store.items)
        guard let request = PermanentLinkCopy(item: item, scene: scope.scene, store: store) else {
          throw CloudError.invalidEndpoint
        }
        let link = try await request.retrieve(in: store) {
          ticket == id && phase == .active && isCurrent()
        }
        try Task.checkCancellation()
        guard ticket == id, isCurrent(), phase == .active, request.isCurrent(in: store) else {
          return
        }
        guard link.matches(input: text) else { throw CloudError.invalidResponse }
        open(item)
      } catch {
        if ticket == id && phase == .active && isCurrent() && !Task.isCancelled { failed = true }
      }
    }
    .onDisappear(perform: clear)
  }

  private func submit() {
    guard canOpen, phase == .active, isCurrent() else { return }
    focused = false
    failed = false
    ticket = UUID()
  }

  private func clear() {
    ticket = nil
    input = ""
    failed = false
    focused = false
  }
}
