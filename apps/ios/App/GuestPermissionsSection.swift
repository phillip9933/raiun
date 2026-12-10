import Foundation
import RaiunCore
import SwiftUI

/// Embedded in the foreground Sharing list; metadata is literal text, never a link.
struct GuestPermissionsSection: View {
  @Environment(\.raiunTheme) private var theme
  @ObservedObject var controller: GuestPermissionsController
  let supported: Bool
  let canBegin: Bool
  let onLoad: () -> Void
  var canManage: (GuestPermission) -> Bool = { _ in false }
  var onEdit: (GuestPermission) -> Void = { _ in }
  var onRevoke: (GuestPermission) -> Void = { _ in }

  init(
    controller: GuestPermissionsController, supported: Bool, canBegin: Bool,
    canManage: @escaping (GuestPermission) -> Bool = { _ in false },
    onEdit: @escaping (GuestPermission) -> Void = { _ in },
    onRevoke: @escaping (GuestPermission) -> Void = { _ in }, onLoad: @escaping () -> Void
  ) {
    self.controller = controller
    self.supported = supported
    self.canBegin = canBegin
    self.canManage = canManage
    self.onEdit = onEdit
    self.onRevoke = onRevoke
    self.onLoad = onLoad
  }

  var body: some View {
    Section {
      Text(
        "Review a named guest before changing access or revoking its invitation. The server checks current permissions again."
      )
      .font(.body).fixedSize(horizontal: false, vertical: true)
      .accessibilityIdentifier("sharing.guests-read-only")
      if !supported {
        Text("Guest invitations are unavailable or disabled on this server.")
          .font(.body).fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("sharing.guests-unavailable")
      } else {
        content
        if controller.busy {
          ProgressView(
            controller.phase == .cancelled
              ? "Finishing the cancelled check…" : "Checking guest invitations…")
          Button(role: .cancel) {
            controller.cancel()
          } label: {
            Text("Cancel guest check").font(.body).fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          }
          .disabled(controller.phase == .cancelled || controller.phase == .unavailable)
          .accessibilityIdentifier("sharing.guests-cancel")
        } else if controller.phase != .unavailable {
          Button(action: onLoad) {
            Text(controller.phase == .idle ? "View guest invitations" : "Refresh guest invitations")
              .font(.body).fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          }
          .disabled(!canBegin)
          .accessibilityIdentifier("sharing.guests-refresh")
        }
      }
    } header: {
      Text("Guest invitations").font(.caption).foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
    } footer: {
      Text(
        "Recipients use the invitation email to open the server’s web client. These records do not prove effective access."
      )
      .font(.caption).foregroundStyle(theme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityIdentifier("sharing.guests-section")
  }

  @ViewBuilder
  private var content: some View {
    if let listing = controller.listing {
      if listing.guests.isEmpty {
        Text("No guest invitations reported for this item.")
          .font(.body).fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("sharing.guests-empty")
      }
      ForEach(listing.guests, id: \.key) { guest in
        VStack(alignment: .leading, spacing: 6) {
          Text(verbatim: guest.email).font(.headline)
          ForEach(guest.roles, id: \.self) { role in
            let name = listing.roles.first { Data($0.id.utf8) == Data(role.utf8) }?.name
            if let name {
              Text(verbatim: name).font(.body)
            } else {
              Text("Role name unavailable").font(.body)
            }
          }
          Text(verbatim: guest.expirationDateTime.map { "Expires: \($0)" } ?? "No expiry reported.")
            .font(.body)
          Text(verbatim: "Permission ID: \(guest.id)").font(.caption)
            .foregroundStyle(theme.mutedText)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sharing.guest-row")
        if canManage(guest) {
          Button("Change guest access") { onEdit(guest) }
            .frame(minHeight: 44).disabled(listing.roles.isEmpty)
            .accessibilityLabel("Change access for \(guest.email)")
            .accessibilityIdentifier("sharing.guest-edit.\(guest.id)")
          Button("Revoke guest invitation", role: .destructive) { onRevoke(guest) }
            .frame(minHeight: 44).accessibilityLabel("Revoke invitation for \(guest.email)")
            .accessibilityIdentifier("sharing.guest-revoke.\(guest.id)")
        }
      }
    }
    if let failure = controller.failure {
      Text(verbatim: failure).font(.body).fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("sharing.guests-error")
    } else if controller.phase == .cancelled {
      Text("The guest invitation check was cancelled.")
        .font(.body).fixedSize(horizontal: false, vertical: true)
    } else if controller.phase == .unavailable {
      Text(AccountGuestPermissionsError.unavailable.localizedDescription)
        .font(.body).fixedSize(horizontal: false, vertical: true)
    }
  }
}
