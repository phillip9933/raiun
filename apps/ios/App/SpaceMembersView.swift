import Foundation
import RaiunCore
import SwiftUI

struct SpaceMembersView: View {
  let context: SpaceMembersContext
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @StateObject private var controller = SpaceMembersController()

  private var available: Bool {
    scenePhase == .active && controller.phase != .unavailable
      && store.spaceMembersContextIsCurrent(context)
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
          Section {
            Text(
              "Members and assigned role names from the last check. Membership cannot be changed here."
            )
              .font(.body).fixedSize(horizontal: false, vertical: true)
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
              if listing.members.isEmpty {
                Text("The server reported no members when this project Space was checked.")
                  .fixedSize(horizontal: false, vertical: true)
                  .accessibilityIdentifier("space-members.empty")
              } else {
                Section("Members") {
                  ForEach(listing.members, id: \.key) { member in
                    VStack(alignment: .leading, spacing: 8) {
                      Text(verbatim: SpaceMemberLabels.name(member)).font(.headline)
                      Text(member.kind == .group ? "Group" : "Member")
                        .foregroundStyle(RaiunTheme.mutedText)
                      ForEach(
                        Array(SpaceMemberLabels.roles(member, in: listing).enumerated()),
                        id: \.offset
                      ) { role in
                        Text(verbatim: role.element).font(.body)
                      }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .contain)
                  }
                }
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
            .disabled(!available || controller.phase == .loading)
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
        .padding().background(.bar)
      }
    }
    .task(id: scenePhase) {
      guard !Task.isCancelled else { return }
      guard store.spaceMembersContextIsCurrent(context) else {
        close()
        return
      }
      if scenePhase == .active && controller.phase == .idle {
        controller.enterActiveScene()
        refresh()
      }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { controller.enterActiveScene() } else { close() }
    }
    .onChange(of: store.spaceMembersContextIsCurrent(context)) { _, current in
      if !current { close() }
    }
    .onChange(of: controller.phase) { _, phase in
      if phase == .unavailable { dismiss() }
    }
    .onDisappear { controller.invalidate() }
  }

  private func refresh() {
    guard available, controller.sceneIsActive, controller.phase != .loading else { return }
    do {
      let services = try store.spaceMembersServices(
        context: context, sceneIsActive: { controller.sceneIsActive })
      controller.load(context: context, using: services)
    } catch {
      guard available else {
        close()
        return
      }
      controller.openingFailed(error)
    }
  }

  private func close() {
    controller.invalidate()
    dismiss()
  }
}
