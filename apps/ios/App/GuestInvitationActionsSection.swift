import SwiftUI

struct GuestInvitationActionsSection: View {
  @Environment(\.raiunTheme) private var theme
  let notice: String?
  let busy: Bool
  let canInvite: Bool
  let onInvite: () -> Void
  let onCancel: () -> Void

  var body: some View {
    Section {
      if let notice {
        Text(verbatim: notice).font(.body).fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("sharing.guest-invitation-status")
      }
      if busy {
        ProgressView("Checking the invitation request…")
        Button("Cancel invitation request", role: .cancel, action: onCancel)
          .font(.body).frame(minHeight: 44)
      }
      Button(action: onInvite) {
        Text("Invite a guest").font(.body).fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      }
      .disabled(!canInvite)
      .accessibilityIdentifier("sharing.guest-invitation-create")
      Text(
        "First check a fresh guest inventory, then review the recipient, access and expiry. Nothing is sent until you choose Send invitation."
      )
      .font(.body).fixedSize(horizontal: false, vertical: true)
    } header: {
      Text("Send an invitation").font(.caption).foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}
