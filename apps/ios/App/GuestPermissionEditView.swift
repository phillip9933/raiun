import Foundation
import RaiunCore
import SwiftUI

@MainActor
struct GuestPermissionEditView: View {
  @Environment(\.raiunTheme) private var theme
  let context: GuestPermissionManagementContext
  @ObservedObject var controller: GuestPermissionManagementController
  let current: @MainActor () -> Bool
  let onSave: @MainActor (GuestPermissionUpdateDraft) -> Void
  let onCancel: @MainActor () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @StateObject private var model = GuestPermissionEditModel()
  private var available: Bool {
    scenePhase == .active && store.guestPermissionsContextIsCurrent(context.source)
      && controller.formIsCurrent(context) && current()
  }
  var body: some View {
    NavigationStack {
      Form {
        if available {
          Section("Selected guest") {
            detail("Account", context.source.sharing.session.account.displayName)
            detail("User", context.source.sharing.session.account.username)
            detail("Server", context.source.sharing.session.account.server.absoluteString)
            detail("Space", context.source.sharing.space.name)
            detail("Item", context.source.sharing.item.name)
            detail("Guest", context.expected.email)
            detail("Permission ID", context.expected.id)
            detail(
              "Current roles",
              context.expected.roles.map { id in
                let name =
                  context.roles.first(where: { $0.id.utf8.elementsEqual(id.utf8) })?.name
                  ?? "Role name unavailable"
                return "\(name) (\(id))"
              }.joined(separator: ", "))
            detail("Current expiry", context.expected.expirationDateTime ?? "No expiry")
          }
          if let review = model.review {
            Section("Review changes") {
              detail("Role", "\(review.role.name) (\(review.role.id))")
              detail("Expiry", review.draft.expirationDateTime ?? "No expiry")
              Text(
                "This changes the selected guest grant. Other shares and Space membership can still affect access."
              )
              .fixedSize(horizontal: false, vertical: true)
              Button("Edit changes") { model.edit() }.frame(minHeight: 44)
            }
          } else {
            Section("Guest access") {
              Picker("Role", selection: Binding(get: { model.roleID }, set: { model.setRole($0) }))
              {
                Text("Choose a role").tag("")
                ForEach(context.roles, id: \.key) { role in
                  Text(verbatim: "\(role.name) (\(role.id))").tag(role.id)
                }
              }.accessibilityIdentifier("guest-management.role")
              Picker(
                "Expiry", selection: Binding(get: { model.expiryMode }, set: { model.setMode($0) })
              ) {
                ForEach(GuestPermissionEditModel.ExpiryMode.allCases, id: \.self) {
                  Text($0.rawValue).tag($0)
                }
              }.accessibilityIdentifier("guest-management.expiry-mode")
              if model.expiryMode == .set {
                DatePicker(
                  "Expires (UTC)",
                  selection: Binding<Date>(get: { model.date }, set: { model.setDate($0) }),
                  displayedComponents: [.date, .hourAndMinute]
                )
                .environment(\.timeZone, TimeZone(secondsFromGMT: 0)!)
              }
              Text(
                "Keep preserves the exact current expiry. If it is expired or uses unsupported precision, choose Remove or set a future whole-second UTC expiry."
              )
              .fixedSize(horizontal: false, vertical: true)
            }
          }
        } else {
          Text("This guest form is no longer current. Cancel and reopen it from a fresh inventory.")
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .font(.body).navigationTitle("Change guest access").navigationBarTitleDisplayMode(.inline)
      .safeAreaInset(edge: .bottom) {
        VStack(spacing: 8) {
          Button {
            guard available else { return }
            if let review = model.review {
              if let draft = model.consume(review.id, context: context) { onSave(draft) }
            } else {
              model.prepare(context)
            }
          } label: {
            Text(model.review == nil ? "Review changes" : "Save changes").font(.body)
              .fixedSize(horizontal: false, vertical: true).foregroundStyle(
                Color(uiColor: .systemBackground)
              )
              .frame(maxWidth: .infinity, minHeight: 48)
          }
          .buttonStyle(.borderedProminent).tint(Color(uiColor: .label))
          .disabled(!available || model.draft(context) == nil).accessibilityIdentifier(
            "guest-management.save")
          Button("Cancel", role: .cancel) {
            model.clear()
            onCancel()
          }
          .frame(minHeight: 44).accessibilityIdentifier("guest-management.cancel")
        }.padding().background(.bar)
      }
      .onChange(of: available) { _, value in if !value { model.clear() } }
      .onDisappear { model.clear() }
    }
  }
  private func detail(_ label: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label).font(.caption).foregroundStyle(theme.mutedText)
      Text(verbatim: value).font(.body)
    }.fixedSize(horizontal: false, vertical: true)
  }
}
