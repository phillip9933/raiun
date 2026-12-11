import RaiunCore
import SwiftUI

struct AccountShareDetailsView: View {
  let kind: LocalizedStringKey
  let isCurrent: @MainActor () -> Bool
  let load: @MainActor () async throws -> AccountShareInventoryDetails
  let revoke: @MainActor (AccountShareInventoryDetails) async throws -> AccountShareInventory
  let locate: @MainActor (AccountShareInventoryDetails) async throws -> Void
  let onRevoked: @MainActor (AccountShareInventory) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var state: LoadState = .loading
  @State private var attempt = UUID()
  @State private var confirmation = false
  @State private var revocation: Task<Void, Never>?
  @State private var locationLookup: Task<Void, Never>?
  @State private var locationUnavailable = false

  private enum LoadState {
    case loading
    case loaded(AccountShareInventoryDetails)
    case unavailable
    case revocationUnconfirmed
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
      .confirmationDialog(
        "Revoke this share?", isPresented: $confirmation, titleVisibility: .visible
      ) {
        Button("Revoke share", role: .destructive) { revokeReviewedShare() }
          .accessibilityIdentifier("shares.inventory.detail.confirm-revoke")
      } message: {
        if current, case .loaded(let details) = state {
          if details.row.kind == .publicLink {
            Text(verbatim: details.row.path ?? String(localized: "Name unavailable"))
          } else if let recipient = details.row.recipientName {
            Text(verbatim: recipient)
          }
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
    .onChange(of: current) { _, valid in if !valid { closeReview() } }
    .onDisappear { closeReview() }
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
      if allowsRevocation(details) {
        Section {
          if revocation != nil {
            ProgressView("Revoking share…")
          } else {
            Button("Revoke share", systemImage: "person.badge.minus", role: .destructive) {
              guard isCurrent() else { return }
              confirmation = true
            }
            .accessibilityIdentifier("shares.inventory.detail.revoke")
          }
        }
      }
      if details.canLocatePublicLinkResource || details.canLocateOrdinaryShareResource {
        Section {
          if locationLookup != nil {
            ProgressView("Locating shared item…")
          } else {
            Button("Locate shared item", systemImage: "folder") { locateReviewedItem(details) }
              .accessibilityIdentifier("shares.inventory.detail.locate")
          }
          if locationUnavailable {
            Text("Raiun could not locate the shared item in this account.")
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("shares.inventory.detail.location-unavailable")
          }
        }
      }
    case .unavailable:
      Text("Share details are unavailable.")
      Button("Try again") { attempt = UUID() }
        .frame(minHeight: 44)
        .accessibilityIdentifier("shares.inventory.detail.retry")
    case .revocationUnconfirmed:
      Text("Raiun could not confirm the change. Refresh share details to check access.")
        .fixedSize(horizontal: false, vertical: true)
      Button("Refresh", systemImage: "arrow.clockwise") { attempt = UUID() }
        .frame(minHeight: 44)
        .accessibilityIdentifier("shares.inventory.detail.refresh")
    }
  }

  private func revokeReviewedShare() {
    guard revocation == nil, isCurrent(), case .loaded(let review) = state,
      allowsRevocation(review)
    else {
      return
    }
    let requested = attempt
    revocation = Task { @MainActor in
      defer { if attempt == requested { revocation = nil } }
      do {
        let refreshed = try await revoke(review)
        guard !Task.isCancelled, isCurrent(), attempt == requested else { return }
        onRevoked(refreshed)
      } catch {
        guard !Task.isCancelled, isCurrent(), attempt == requested else { return }
        state = .revocationUnconfirmed
      }
    }
  }

  private func allowsRevocation(_ details: AccountShareInventoryDetails) -> Bool {
    guard details.row.path != nil else { return false }
    if details.canRevokePublicLink { return true }
    return details.canRevoke && details.row.recipientName != nil
  }

  private func locateReviewedItem(_ review: AccountShareInventoryDetails) {
    guard locationLookup == nil, isCurrent(),
      review.canLocatePublicLinkResource || review.canLocateOrdinaryShareResource
    else { return }
    let requested = attempt
    locationUnavailable = false
    locationLookup = Task { @MainActor in
      defer { if attempt == requested { locationLookup = nil } }
      do {
        try await locate(review)
      } catch {
        guard !Task.isCancelled, isCurrent(), attempt == requested else { return }
        locationUnavailable = true
      }
    }
  }

  private func closeReview() {
    confirmation = false
    revocation?.cancel()
    revocation = nil
    locationLookup?.cancel()
    locationLookup = nil
    locationUnavailable = false
    state = .unavailable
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
