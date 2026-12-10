import Foundation
import RaiunCore
import SwiftUI

@MainActor
struct GuestInvitationCreateView: View {
  @Environment(\.raiunTheme) private var theme
  let context: GuestInvitationFormContext
  let current: @MainActor () -> Bool
  let onSend: @MainActor (GuestInvitationCreateDraft) -> Void
  let onCancel: @MainActor () -> Void
  @EnvironmentObject private var store: AppStore
  @ObservedObject private var controller: GuestInvitationCreateController
  @Environment(\.scenePhase) private var scenePhase
  @StateObject private var model: GuestInvitationFormModel
  @FocusState private var emailFocused: Bool
  @ScaledMetric(relativeTo: .body) private var lineMinimum = 24

  init(
    context: GuestInvitationFormContext, controller: GuestInvitationCreateController,
    model: GuestInvitationFormModel? = nil,
    current: @escaping @MainActor () -> Bool,
    onSend: @escaping @MainActor (GuestInvitationCreateDraft) -> Void,
    onCancel: @escaping @MainActor () -> Void
  ) {
    self.context = context
    self.controller = controller
    self.current = current
    self.onSend = onSend
    self.onCancel = onCancel
    _model = StateObject(wrappedValue: model ?? GuestInvitationFormModel())
  }

  private var available: Bool {
    scenePhase == .active && controller.formIsCurrent(context)
      && store.guestPermissionsContextIsCurrent(context.source) && current()
  }

  var body: some View {
    NavigationStack {
      Form {
        if available {
          accountSection
          if let review = model.review {
            Section {
              detail("Email", review.draft.email)
              detail("Role", "\(review.role.name) (\(review.role.id))")
              detail("Expiry", review.draft.expirationDateTime ?? "No expiry requested")
              Text(
                "Send an invitation email for this item. The recipient uses the server’s web client."
              )
              .font(.body).fixedSize(horizontal: false, vertical: true)
              Button("Edit invitation") { model.edit() }
                .font(.body).frame(minHeight: 44)
            } header: {
              caption("Review invitation")
            }
          } else {
            editor
          }
          Section {
            Text(
              "Server rules can apply an expiry when none is requested. Email delivery is not confirmed in this app."
            )
            .font(.body).fixedSize(horizontal: false, vertical: true)
          }
        } else {
          Text(
            "This invitation form is no longer current. Cancel and open it again from a fresh guest inventory."
          )
          .font(.body).fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("guest-invitation.unavailable")
        }
      }
      .font(.body)
      .navigationTitle("Invite a guest")
      .navigationBarTitleDisplayMode(.inline)
      .scrollDismissesKeyboard(.interactively)
      .safeAreaInset(edge: .bottom) { actions }
      .toolbar {
        ToolbarItemGroup(placement: .keyboard) {
          Spacer()
          Button("Done") { emailFocused = false }
        }
      }
      .onChange(of: available) { _, value in if !value { clear() } }
      .onDisappear { clear() }
    }
  }

  private var accountSection: some View {
    Section {
      detail("Account", context.source.sharing.session.account.displayName)
      detail("Signed in as", context.source.sharing.session.account.username)
      detail("Server", context.source.sharing.session.account.server.absoluteString)
      detail("Space", context.source.sharing.space.name)
      detail("Item", context.source.sharing.item.name)
      let rootCount = context.source.sharing.space.davRoot.pathComponents.count
      detail(
        "Location",
        "/"
          + context.source.sharing.item.url.pathComponents.dropFirst(rootCount).joined(
            separator: "/"))
    } header: {
      caption("Invitation target")
    }
  }

  private var editor: some View {
    Section {
      VStack(alignment: .leading, spacing: 4) {
        caption("Guest email")
        TextField(
          "guest@example.com", text: Binding(get: { model.email }, set: { model.setEmail($0) })
        )
        .font(.body).fixedSize(horizontal: false, vertical: true).frame(minHeight: lineMinimum)
        .keyboardType(.emailAddress).textContentType(.emailAddress)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .submitLabel(.done).focused($emailFocused).onSubmit { emailFocused = false }
        .accessibilityLabel("Guest email")
        .accessibilityIdentifier("guest-invitation.email")
      }
      Picker("Role", selection: Binding(get: { model.roleID }, set: { model.setRole($0) })) {
        Text("Choose a role").tag("")
        ForEach(context.roles, id: \.key) { role in
          Text(verbatim: "\(role.name) (\(role.id))").tag(role.id)
        }
      }.accessibilityIdentifier("guest-invitation.role")
      Toggle(
        "Set an expiry",
        isOn: Binding(get: { model.usesExpiry }, set: { model.setUsesExpiry($0) })
      )
      .accessibilityIdentifier("guest-invitation.set-expiry")
      if model.usesExpiry {
        DatePicker(
          "Expires (UTC)",
          selection: Binding<Date>(get: { model.expiry }, set: { model.setExpiry($0) }),
          displayedComponents: [.date, .hourAndMinute]
        )
        .environment(\.timeZone, TimeZone(secondsFromGMT: 0)!)
        .accessibilityIdentifier("guest-invitation.expiry")
        detail("Exact expiry", model.expiryString ?? "")
      }
      if (!model.email.isEmpty || !model.roleID.isEmpty) && model.draft(roles: context.roles) == nil
      {
        Text(GuestInvitationCreateError.invalidDraft.localizedDescription)
          .font(.body).fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("guest-invitation.validation")
      }
    } header: {
      caption("Recipient and access")
    }
  }

  private var actions: some View {
    VStack(spacing: 8) {
      if let review = model.review {
        Button {
          guard available, let draft = model.consume(review.id, roles: context.roles) else {
            return
          }
          emailFocused = false
          onSend(draft)
        } label: {
          Text("Send invitation").font(.body).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(uiColor: .label))
        .disabled(!available || model.draft(roles: context.roles) == nil)
        .accessibilityIdentifier("guest-invitation.send")
      } else {
        Button {
          guard available else { return }
          emailFocused = false
          model.prepareReview(roles: context.roles)
        } label: {
          Text("Review invitation").font(.body).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(uiColor: .label))
        .disabled(!available || model.draft(roles: context.roles) == nil)
        .accessibilityIdentifier("guest-invitation.review")
      }
      Button("Cancel", role: .cancel) {
        clear()
        onCancel()
      }
      .font(.body).frame(maxWidth: .infinity, minHeight: 44)
      .accessibilityIdentifier("guest-invitation.cancel")
    }.padding().background(.bar)
  }
  private func detail(_ label: String, _ value: String) -> some View {
    LabeledContent {
      Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
    } label: {
      Text(verbatim: label).foregroundStyle(theme.mutedText)
    }
  }
  private func caption(_ text: String) -> some View {
    Text(verbatim: text).font(.caption).foregroundStyle(theme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
  }
  private func clear() {
    emailFocused = false
    model.clear()
  }
}
