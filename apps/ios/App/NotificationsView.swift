import Foundation
import RaiunCore
import SwiftUI

struct NotificationsView: View {
  let context: AccountSearchContext
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @StateObject private var controller = NotificationsController()

  private var available: Bool {
    scenePhase == .active && controller.phase != .unavailable
      && store.notificationsContextIsCurrent(context)
  }

  var body: some View {
    NavigationStack {
      List {
        if available {
          Section {
            Text(verbatim: context.account.displayName).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.account.server.host ?? "")
              .font(.body).foregroundStyle(RaiunTheme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityLabel("Server: \(context.account.server.host ?? "")")
          }
          Section {
            Text("Server notifications from the last check. Messages are not marked read here.")
              .font(.body).fixedSize(horizontal: false, vertical: true)
          }
          switch controller.phase {
          case .idle:
            EmptyView()
          case .loading:
            Section {
              ProgressView("Checking notifications…")
              Button("Cancel check", role: .cancel) { controller.cancel() }
                .frame(minHeight: 44)
                .accessibilityIdentifier("notifications.cancel")
            }
          case .cancelled:
            Text("Check cancelled. Use Refresh to check again.")
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("notifications.cancelled")
          case .failed:
            Text(verbatim: controller.failure ?? "Notifications could not be checked.")
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("notifications.error")
          case .loaded:
            if controller.records.isEmpty {
              Text("The server reported no notifications when this account was checked.")
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("notifications.empty")
            } else {
              Section("Messages") {
                ForEach(controller.records, id: \.key) { entry in
                  VStack(alignment: .leading, spacing: 8) {
                    if entry.subject.isEmpty && entry.message.isEmpty {
                      Text("Notification").font(.body)
                    }
                    if !entry.subject.isEmpty { Text(verbatim: entry.subject).font(.headline) }
                    if !entry.message.isEmpty { Text(verbatim: entry.message).font(.body) }
                    Text(entry.recordedAt, format: .dateTime.year().month().day().hour().minute())
                      .font(.body).foregroundStyle(RaiunTheme.mutedText)
                  }
                  .fixedSize(horizontal: false, vertical: true)
                  .accessibilityElement(children: .contain)
                }
              }
            }
          case .unavailable:
            EmptyView()
          }
        } else {
          Text(AccountNotificationsError.unavailable.localizedDescription)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("notifications.unavailable")
        }
      }
      .accessibilityIdentifier("notifications.list")
      .opaqueNavigationBarOnModernIOS()
      .navigationTitle("Notifications")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
            .disabled(!available || controller.phase == .loading)
            .accessibilityIdentifier("notifications.refresh")
        }
      }
      .safeAreaInset(edge: .bottom) {
        Button(action: close) {
          Text("Close").font(.body).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.borderedProminent).tint(Color(uiColor: .label))
        .accessibilityIdentifier("notifications.close")
        .padding().background(.bar)
      }
    }
    .task(id: scenePhase) {
      guard !Task.isCancelled else { return }
      guard store.notificationsContextIsCurrent(context) else {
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
    .onChange(of: store.notificationsContextIsCurrent(context)) { _, current in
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
      let services = try store.notificationsServices(
        context: context, sceneIsActive: { controller.sceneIsActive })
      controller.load(using: services)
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
