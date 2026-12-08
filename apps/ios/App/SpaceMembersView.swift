import Foundation
import RaiunCore
import SwiftUI

struct SpaceMembersView: View {
  let context: SpaceMembersContext
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var confirmation: SpaceMemberRoleChange?
  @State private var ownerSceneRevision: UUID?
  @StateObject private var controller = SpaceMembersController()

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
            Text(verbatim: context.space.name).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.session.account.displayName).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.session.account.server.host ?? "")
              .font(.body).foregroundStyle(RaiunTheme.mutedText)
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
              members(listing)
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
        .disabled(controller.phase == .changingRole)
        .padding().background(.bar)
      }
    }
    .interactiveDismissDisabled(controller.phase == .changingRole)
    .alert(
      "Change role?",
      isPresented: Binding(
        get: { available && controller.phase == .loaded && confirmation != nil },
        set: { if !$0 { confirmation = nil } }),
      presenting: confirmation
    ) { change in
      Button("Change role") { confirm(change) }
      Button("Cancel", role: .cancel) { confirmation = nil }
    } message: { change in
      Text("Change the role for \(SpaceMemberLabels.name(change.member)) to \(change.role.name)?")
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

  private func memberRow(_ member: SpaceMember, in listing: SpaceMembersListing) -> some View {
    let name = SpaceMemberLabels.name(member)
    let choices = controller.roleChoices(for: member)
    return VStack(alignment: .leading, spacing: 8) {
      Text(verbatim: name).font(.headline)
      Text(member.kind == .group ? "Group" : "Member")
        .foregroundStyle(RaiunTheme.mutedText)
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
              confirmation = controller.prepareRoleChange(member: member, role: role)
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

  private func close() {
    confirmation = nil
    controller.invalidate()
    dismiss()
  }
}
