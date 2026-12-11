import RaiunCore
import SwiftUI

struct AccountShareDetailsView: View {
  let kind: LocalizedStringKey
  let isCurrent: @MainActor () -> Bool
  let load: @MainActor () async throws -> AccountShareInventoryDetails
  let revoke: @MainActor (AccountShareInventoryDetails) async throws -> AccountShareInventory
  let locate: @MainActor (AccountShareInventoryDetails) async throws -> Void
  let copyLink: @MainActor (AccountShareInventoryDetails) async throws -> Void
  let onRevoked: @MainActor (AccountShareInventory) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var state: LoadState = .loading
  @State private var attempt = UUID()
  @State private var confirmation = false
  @State private var revocation: Task<Void, Never>?
  @State private var locationLookup: Task<Void, Never>?
  @State private var locationUnavailable = false
  @State private var copying: Task<Void, Never>?
  @State private var copyResult: CopyResult?

  private enum LoadState {
    case loading
    case loaded(AccountShareInventoryDetails)
    case unavailable
    case revocationUnconfirmed
  }

  private enum CopyResult: Equatable { case copied, unverified }

  private var working: Bool { revocation != nil || locationLookup != nil || copying != nil }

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
      if details.canLocatePublicLinkResource {
        copyLinkSection(details)
      }
      if allowsRevocation(details) {
        Section {
          if revocation != nil {
            ProgressView("Revoking share…")
          } else {
            Button("Revoke share", systemImage: "person.badge.minus", role: .destructive) {
              guard isCurrent(), !working else { return }
              confirmation = true
            }
            .disabled(working)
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
              .disabled(working)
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

  private func copyLinkSection(_ details: AccountShareInventoryDetails) -> some View {
    Section {
      if copying != nil {
        ProgressView("Checking sharing…")
      } else {
        Button("Copy link", systemImage: "doc.on.doc") { copyReviewedLink(details) }
          .disabled(working || copyResult == .unverified)
          .accessibilityIdentifier("shares.inventory.detail.copy-link")
      }
      if let copyResult {
        Group {
          switch copyResult {
          case .copied: Text(PublicLinkCopyFeedback.message)
          case .unverified:
            Text(PublicLinkCopyFeedback.verificationFailed)
          }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("shares.inventory.detail.copy-status")
        if copyResult == .unverified {
          Button("Refresh", systemImage: "arrow.clockwise") {
            self.copyResult = nil
            attempt = UUID()
          }
          .disabled(working)
        }
      }
    }
  }

  private func revokeReviewedShare() {
    guard !working, isCurrent(), case .loaded(let review) = state,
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
    guard !working, isCurrent(),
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

  private func copyReviewedLink(_ review: AccountShareInventoryDetails) {
    guard !working, copyResult != .unverified, isCurrent(), review.canLocatePublicLinkResource
    else { return }
    let requested = attempt
    copyResult = nil
    copying = Task { @MainActor in
      defer { if attempt == requested { copying = nil } }
      do {
        try await copyLink(review)
        guard !Task.isCancelled, isCurrent(), attempt == requested else { return }
        copyResult = .copied
      } catch {
        guard !Task.isCancelled, isCurrent(), attempt == requested else { return }
        copyResult = .unverified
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
    copying?.cancel()
    copying = nil
    copyResult = nil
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
