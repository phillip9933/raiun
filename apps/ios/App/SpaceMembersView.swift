import Foundation
import RaiunCore
import SwiftUI

struct SpaceMembersView: View {
  @Environment(\.raiunTheme) private var theme
  let context: SpaceMembersContext
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var confirmation: MemberConfirmation?
  @State private var ownerSceneRevision: UUID?
  @StateObject private var controller = SpaceMembersController()

  private enum MemberConfirmation {
    case role(SpaceMemberRoleChange)
    case removal(SpaceMemberRemoval)

    var title: LocalizedStringKey {
      switch self {
      case .role: "Change role?"
      case .removal: "Remove member?"
      }
    }
  }

  private var available: Bool {
    scenePhase == .active && ownerSceneIsCurrent && controller.phase != .unavailable
      && store.spaceMembersContextIsCurrent(context)
  }

  private var ownerSceneIsCurrent: Bool {
    guard let ownerSceneRevision else { return true }
    return sceneID.flatMap { store.appLock.ownerSceneRevision($0) } == ownerSceneRevision
  }

  var body: some View {
    NavigationStack {
      List {
        if available {
          Section {
            if context.vault != nil {
              Label(
                "Members also need the encryption password. Share it separately.",
                systemImage: "lock"
              )
              .font(.footnote)
            }
            Text(verbatim: context.space.name).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.session.account.displayName).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.session.account.server.host ?? "")
              .font(.body).foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityLabel("Server: \(context.session.account.server.host ?? "")")
          }
          switch controller.phase {
          case .idle:
            EmptyView()
          case .loading:
            Section {
              ProgressView("Checking Space members…")
              Button("Cancel check", role: .cancel) { controller.cancel() }
                .frame(minHeight: 44)
                .accessibilityIdentifier("space-members.cancel")
            }
          case .changingRole:
            ProgressView("Changing role…")
              .accessibilityIdentifier("space-members.changing-role")
          case .inviting:
            ProgressView("Adding member…")
              .accessibilityIdentifier("space-members.inviting")
          case .removing:
            ProgressView("Removing member…")
              .accessibilityIdentifier("space-members.removing")
          case .cancelled:
            Text("Check cancelled. Use Refresh to check again.")
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("space-members.cancelled")
          case .failed:
            Text(verbatim: controller.failure ?? "Space members could not be checked.")
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("space-members.error")
          case .loaded:
            if let listing = controller.listing {
              if let draft = controller.draft {
                invitationComposer(draft)
              } else {
                members(listing)
              }
            }
          case .unavailable:
            EmptyView()
          }
        } else {
          Text(SpaceMembersError.unavailable.localizedDescription)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("space-members.unavailable")
        }
      }
      .accessibilityIdentifier("space-members.list")
      .opaqueNavigationBarOnModernIOS()
      .navigationTitle("Space members")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
            .disabled(!available || controller.isWorking)
            .accessibilityIdentifier("space-members.refresh")
        }
      }
      .safeAreaInset(edge: .bottom) {
        Button(action: close) {
          Text("Close").font(.body).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.borderedProminent).tint(Color(uiColor: .label))
        .accessibilityIdentifier("space-members.close")
        .disabled(controller.isMutating)
        .padding().background(.bar)
      }
    }
    .interactiveDismissDisabled(controller.isMutating)
    .alert(
      confirmation?.title ?? "Change role?",
      isPresented: Binding(
        get: { available && controller.phase == .loaded && confirmation != nil },
        set: { if !$0 { confirmation = nil } }),
      presenting: confirmation
    ) { action in
      switch action {
      case .role(let change):
        Button("Change role") { confirm(change) }
      case .removal(let removal):
        Button("Remove member", role: .destructive) { confirmRemoval(removal) }
      }
      Button("Cancel", role: .cancel) { confirmation = nil }
    } message: { action in
      switch action {
      case .role(let change):
        Text("Change the role for \(SpaceMemberLabels.name(change.member)) to \(change.role.name)?")
      case .removal(let removal):
        let name = SpaceMemberLabels.name(removal.member)
        let space = context.space.name
        let account = context.session.account.displayName
        Text("Remove the direct grant for \(name) from \(space) on \(account)?")
      }
    }
    .task(id: scenePhase) {
      guard !Task.isCancelled else { return }
      guard store.spaceMembersContextIsCurrent(context) else {
        close()
        return
      }
      if scenePhase == .active && controller.phase == .idle {
        ownerSceneRevision = sceneID.flatMap { store.appLock.ownerSceneRevision($0) }
        controller.enterActiveScene()
        refresh()
      }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { controller.enterActiveScene() } else { close() }
    }
    .onChange(of: ownerSceneIsCurrent) { _, current in
      if !current { close() }
    }
    .onChange(of: store.spaceMembersContextIsCurrent(context)) { _, current in
      if !current { close() }
    }
    .onChange(of: controller.phase) { _, phase in
      if phase != .loaded { confirmation = nil }
      if phase == .unavailable { dismiss() }
    }
    .onDisappear {
      confirmation = nil
      controller.invalidate()
    }
  }

  private func refresh() {
    guard available, controller.sceneIsActive, !controller.isWorking else { return }
    do {
      let services = try makeServices()
      controller.load(context: context, using: services)
    } catch {
      guard available else {
        close()
        return
      }
      controller.openingFailed(error)
    }
  }

  @ViewBuilder private func members(_ listing: SpaceMembersListing) -> some View {
    if controller.roleChanged {
      Text("Role changed.")
        .accessibilityIdentifier("space-members.role-changed")
    }
    if controller.invitationSent {
      Text("Member added.")
        .accessibilityIdentifier("space-members.invite-added")
    }
    if controller.memberRemoved {
      Text("Direct grant removed.")
        .accessibilityIdentifier("space-members.member-removed")
    }
    if controller.canOpenInvitation {
      Button("Add member") {
        guard available else { return }
        confirmation = nil
        controller.openInvitation()
      }
      .frame(minHeight: 44)
      .accessibilityIdentifier("space-members.invite-open")
    }
    if listing.members.isEmpty {
      Text("The server reported no members when this project Space was checked.")
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("space-members.empty")
    } else {
      Section("Members") {
        ForEach(listing.members, id: \.key) { member in
          memberRow(member, in: listing)
        }
      }
    }
  }

  @ViewBuilder private func invitationComposer(
    _ draft: SpaceMembersController.InvitationDraft
  ) -> some View {
    if let review = draft.review {
      Section("Review Space access") {
        Text(verbatim: review.plan.recipient.name).font(.headline)
          .fixedSize(horizontal: false, vertical: true)
        Text(review.plan.recipient.kind == .group ? "Group" : "Member")
          .foregroundStyle(theme.mutedText)
        Text("Role: \(review.plan.role.name)")
          .fixedSize(horizontal: false, vertical: true)
        Button("Add member") { sendInvitation(reviewID: review.id) }
          .frame(minHeight: 44)
          .accessibilityIdentifier("space-members.invite-confirm")
        Button("Edit selection") { controller.editInvitationReview(reviewID: review.id) }
          .frame(minHeight: 44)
      }
    } else {
      Section("Find a member or group") {
        Picker(
          "Search for",
          selection: Binding(
            get: { controller.draft?.kind == .group },
            set: {
              controller.editInvitation(
                query: controller.draft?.query ?? "", kind: $0 ? .group : .user)
            })
        ) {
          Text("Member").tag(false)
          Text("Group").tag(true)
        }
        .accessibilityIdentifier("space-members.invite-kind")

        TextField(
          "Name",
          text: Binding(
            get: { controller.draft?.query ?? "" },
            set: { controller.editInvitation(query: $0, kind: controller.draft?.kind ?? .user) })
        )
        .submitLabel(.search)
        .onSubmit(searchInvitation)
        .frame(minHeight: 44)
        .accessibilityIdentifier("space-members.invite-query")
        Button("Search directory", action: searchInvitation)
          .frame(minHeight: 44)
          .disabled(
            draft.searching
              || draft.query.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count < 2
          )
          .accessibilityIdentifier("space-members.invite-search")
        if draft.searching {
          ProgressView("Searching directory…")
        }
      }
      invitationResults(draft)
      if let recipient = draft.recipient {
        invitationRolePicker(draft, recipient: recipient)
      }
      if let message = draft.message {
        Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
      }
    }

    Button("Cancel invitation", role: .cancel) { controller.closeInvitation() }
      .frame(minHeight: 44)
      .accessibilityIdentifier("space-members.invite-cancel")
  }

  @ViewBuilder private func invitationResults(
    _ draft: SpaceMembersController.InvitationDraft
  ) -> some View {
    if let results = draft.results {
      Section("Search results") {
        if results.isEmpty {
          Text("No selectable results. Try a different name.")
            .fixedSize(horizontal: false, vertical: true)
        }
        ForEach(results, id: \.key) { recipient in
          Button {
            guard available else { return }
            controller.selectInvitationRecipient(recipient, draftID: draft.id)
          } label: {
            invitationChoice(recipient.name, selected: draft.recipient?.key == recipient.key)
          }
          .accessibilityAddTraits(draft.recipient?.key == recipient.key ? .isSelected : [])
        }
      }
    }
  }

  private func invitationRolePicker(
    _ draft: SpaceMembersController.InvitationDraft, recipient: SpaceMemberInviteRecipient
  ) -> some View {
    Section("Choose a role") {
      Text(verbatim: recipient.name).font(.headline)
        .fixedSize(horizontal: false, vertical: true)
      ForEach(controller.invitationRoles, id: \.key) { role in
        Button {
          guard available else { return }
          controller.selectInvitationRole(role, draftID: draft.id)
        } label: {
          invitationChoice(role.name, selected: draft.role?.key == role.key)
        }
        .accessibilityAddTraits(draft.role?.key == role.key ? .isSelected : [])
      }
      Button("Review invitation") {
        guard available else { return }
        controller.reviewInvitation(draftID: draft.id)
      }
      .disabled(draft.role == nil)
      .frame(minHeight: 44)
      .accessibilityIdentifier("space-members.invite-review")
    }
  }

  private func invitationChoice(_ name: String, selected: Bool) -> some View {
    HStack(alignment: .firstTextBaseline) {
      Text(verbatim: name).fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 8)
      if selected {
        Image(systemName: "checkmark").accessibilityHidden(true)
      }
    }
    .frame(minHeight: 44)
    .contentShape(Rectangle())
  }

  private func searchInvitation() {
    guard available, controller.sceneIsActive, controller.draft != nil else { return }
    do {
      controller.searchInvitation(context: context, using: try makeServices())
    } catch {
      controller.invitationSearchFailed()
    }
  }

  private func sendInvitation(reviewID: UUID) {
    guard available, controller.sceneIsActive, controller.draft?.review?.id == reviewID else {
      return
    }
    do {
      controller.sendInvitation(reviewID: reviewID, context: context, using: try makeServices())
    } catch {
      controller.invitationOpeningFailed(SpaceMemberInvitationError.unavailable)
    }
  }

  private func memberRow(_ member: SpaceMember, in listing: SpaceMembersListing) -> some View {
    let name = SpaceMemberLabels.name(member)
    let choices = controller.roleChoices(for: member)
    let removal = controller.prepareRemoval(member: member)
    return VStack(alignment: .leading, spacing: 8) {
      Text(verbatim: name).font(.headline)
      Text(member.kind == .group ? "Group" : "Member")
        .foregroundStyle(theme.mutedText)
      ForEach(
        Array(SpaceMemberLabels.roles(member, in: listing).enumerated()), id: \.offset
      ) { role in
        Text(verbatim: role.element).font(.body)
      }
      if !choices.isEmpty {
        Menu {
          ForEach(choices, id: \.key) { role in
            Button {
              guard available else { return }
              confirmation = controller.prepareRoleChange(member: member, role: role).map {
                .role($0)
              }
            } label: {
              Text(verbatim: role.name)
            }
          }
        } label: {
          Text("Change role").frame(minHeight: 44)
        }
        .accessibilityLabel("Change role for \(name)")
        .accessibilityIdentifier("space-members.change-role")
      }
      if let removal {
        Button(role: .destructive) {
          guard available else { return }
          confirmation = .removal(removal)
        } label: {
          Text("Remove member")
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Remove member \(name)")
        .accessibilityIdentifier("space-members.remove-member")
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .contain)
  }

  private func makeServices() throws -> SpaceMembersServices {
    let controller = controller
    let store = store
    let revision = ownerSceneRevision
    let scene = revision == nil ? nil : sceneID
    return try store.spaceMembersServices(
      context: context,
      sceneIsActive: {
        guard controller.sceneIsActive else { return false }
        guard let revision, let scene else { return true }
        return store.appLock.ownerSceneRevision(scene) == revision
      }, ownerScene: scene)
  }

  private func confirm(_ change: SpaceMemberRoleChange) {
    confirmation = nil
    guard available, controller.sceneIsActive, controller.phase == .loaded else { return }
    do {
      let services = try makeServices()
      controller.changeRole(change, context: context, using: services)
    } catch {
      guard available else {
        close()
        return
      }
      controller.roleChangeOpeningFailed(SpaceMemberRoleChangeError.unavailable)
    }
  }

  private func confirmRemoval(_ removal: SpaceMemberRemoval) {
    confirmation = nil
    guard available, controller.sceneIsActive, controller.phase == .loaded else { return }
    do {
      controller.removeMember(removal, context: context, using: try makeServices())
    } catch {
      guard available else {
        close()
        return
      }
      controller.removalOpeningFailed(SpaceMemberRemovalError.unavailable)
    }
  }

  private func close() {
    confirmation = nil
    controller.invalidate()
    dismiss()
  }
}
