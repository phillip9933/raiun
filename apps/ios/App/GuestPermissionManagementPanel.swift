import Foundation
import RaiunCore
import SwiftUI

@MainActor
struct GuestPermissionManagementPanel: View {
  let context: ItemSharingContext
  @ObservedObject var controller: GuestPermissionManagementController
  let canBegin: @MainActor () -> Bool
  let onAccepted: @MainActor () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    Section {
      if let notice = controller.notice(id: context.id) {
        Text(verbatim: notice).font(.body).fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("sharing.guests-management-status")
      }
      if controller.busy {
        ProgressView("Finishing guest change…")
        Button("Cancel guest change", role: .cancel) { controller.cancel() }
          .frame(minHeight: 44).disabled(!controller.canCancel(id: context.id))
          .accessibilityIdentifier("sharing.guests-management-cancel")
      }
    }
    .sheet(
      item: Binding(
        get: {
          scenePhase == .active ? controller.selectedContext(id: context.id, revoking: false) : nil
        },
        set: { value in
          if value == nil, let old = controller.selectedContext(id: context.id, revoking: false) {
            controller.dismissForm(old)
          }
        }
      )
    ) { selected in
      GuestPermissionEditView(
        context: selected, controller: controller, current: canBegin,
        onSave: { send(selected, draft: $0) }, onCancel: { controller.dismissForm(selected) })
    }
    .confirmationDialog(
      "Revoke this guest invitation?",
      isPresented: Binding(
        get: {
          scenePhase == .active && controller.selectedContext(id: context.id, revoking: true) != nil
        },
        set: { value in
          if !value, let old = controller.selectedContext(id: context.id, revoking: true) {
            controller.dismissForm(old)
          }
        }
      ), titleVisibility: .visible,
      presenting: controller.selectedContext(id: context.id, revoking: true)
    ) { selected in
      Button("Revoke invitation", role: .destructive) { send(selected, draft: nil) }
        .accessibilityIdentifier("guest-management.revoke-confirm")
      Button("Cancel", role: .cancel) { controller.dismissForm(selected) }
    } message: { selected in
      Text(
        verbatim:
          "Guest: \(selected.expected.email)\nPermission: \(selected.expected.id)\nItem: \(context.item.name)\nAccount: \(context.session.account.displayName)\nUser: \(context.session.account.username)\nServer: \(context.session.account.server.host ?? "")\nThis removes only the selected grant. Other shares and Space membership can still provide access."
      )
    }
  }
  private func send(
    _ selected: GuestPermissionManagementContext, draft: GuestPermissionUpdateDraft?
  ) {
    guard canBegin(), store.guestPermissionsContextIsCurrent(selected.source) else { return }
    let services = store.guestPermissionMutationServices(
      context: selected.source, canBegin: canBegin,
      sceneIsActive: { scenePhase == .active })
    if controller.send(selected, draft: draft, using: services) != nil { onAccepted() }
  }
}
