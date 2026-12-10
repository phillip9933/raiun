import RaiunCore
import SwiftUI

struct AccountShareDetailsView: View {
  let kind: LocalizedStringKey
  let isCurrent: @MainActor () -> Bool
  let load: @MainActor () async throws -> AccountShareInventoryDetails

  @Environment(\.dismiss) private var dismiss
  @State private var state: LoadState = .loading
  @State private var attempt = UUID()

  private enum LoadState {
    case loading
    case loaded(AccountShareInventoryDetails)
    case unavailable
  }

  var body: some View {
    let current = isCurrent()
    NavigationStack {
      List {
        if current {
          content
        } else {
          Text("Share details are unavailable.")
        }
      }
      .accessibilityIdentifier("shares.inventory.detail")
      .privacySensitive()
      .navigationTitle("Share details")
      .navigationBarTitleDisplayMode(.inline)
      .opaqueNavigationBarOnModernIOS()
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Close") { dismiss() }
            .accessibilityIdentifier("shares.inventory.detail.close")
        }
      }
    }
    .task(id: attempt) {
      guard !Task.isCancelled, isCurrent() else { return }
      let requested = attempt
      state = .loading
      do {
        let result = try await load()
        guard !Task.isCancelled, isCurrent(), attempt == requested else { return }
        state = .loaded(result)
      } catch {
        guard !Task.isCancelled, isCurrent(), attempt == requested else { return }
        state = .unavailable
      }
    }
    .onChange(of: current) { _, valid in if !valid { state = .unavailable } }
    .onDisappear { state = .unavailable }
  }

  @ViewBuilder private var content: some View {
    switch state {
    case .loading:
      ProgressView("Checking sharing…")
    case .loaded(let details):
      Section {
        Text(verbatim: details.row.path ?? String(localized: "Name unavailable"))
          .font(.headline)
          .fixedSize(horizontal: false, vertical: true)
        Text(kind)
        if let recipient = details.row.recipientName {
          LabeledContent("Recipient") { Text(verbatim: recipient) }
        }
        if let label = details.row.label {
          LabeledContent("Label") { Text(verbatim: label) }
        }
        if let expiration = details.row.expiration {
          LabeledContent("Expiration") { Text(verbatim: expiration) }
        }
      }
      Section("Permissions") {
        Text(verbatim: details.permissions.displayDescription)
          .fixedSize(horizontal: false, vertical: true)
      }
    case .unavailable:
      Text("Share details are unavailable.")
      Button("Try again") { attempt = UUID() }
        .frame(minHeight: 44)
        .accessibilityIdentifier("shares.inventory.detail.retry")
    }
  }
}

extension ItemSharePermissions {
  var displayDescription: String {
    switch self {
    case .recognizedBits(let bits):
      let labels: [(Int, LocalizedStringResource)] = [
        (1, "Can view"), (2, "Can edit"), (4, "Can add files"), (8, "Can delete"),
        (16, "Can share"),
      ]
      let allowed = labels.filter { bits & $0.0 != 0 }.map { String(localized: $0.1) }
      return allowed.isEmpty
        ? String(localized: "No permissions reported.") : allowed.joined(separator: ", ")
    case .unsupportedBits: return String(localized: "Permissions could not be interpreted.")
    case .unspecified: return String(localized: "Permissions not provided.")
    }
  }
}
