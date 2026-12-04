import Foundation
import RaiunCore
import SwiftUI

struct NotificationsView: View {
  let context: AccountSearchContext
  @EnvironmentObject private var store: AppStore

  var body: some View {
    NotificationsContent(context: context, dismissal: store.notificationDismissals)
  }
}

private struct NotificationsContent: View {
  let context: AccountSearchContext
  @ObservedObject var dismissal: NotificationDismissalController
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @StateObject private var controller = NotificationsController()
  @State private var presentationID = UUID()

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
            Text(verbatim: context.account.username)
              .font(.body).foregroundStyle(RaiunTheme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityLabel("User: \(context.account.username)")
          }
          Section {
            Text(
              "Server notifications from the last check. Mark as read removes only the notification from this inbox; it does not accept or change a share."
            )
            .font(.body).fixedSize(horizontal: false, vertical: true)
          }
          if let notice = dismissal.notice(id: presentationID) {
            Section {
              Text(verbatim: notice).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("notifications.dismiss.status")
              if dismissal.busy {
                ProgressView("Finishing notification request…")
                if dismissal.canCancel(id: presentationID) {
                  Button("Cancel request", role: .cancel) { dismissal.cancel(id: presentationID) }
                    .frame(minHeight: 44).accessibilityIdentifier("notifications.dismiss.cancel")
                }
              }
            }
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
                    if entry.id.utf8.elementsEqual("deprovision".utf8) {
                      Text("This server-wide notice cannot be marked read here.")
                        .font(.body).foregroundStyle(RaiunTheme.mutedText)
                    } else {
                      Button("Mark as read") { dismissal.choose(entry, id: presentationID) }
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44)
                        .disabled(
                          !dismissal.canSelect(entry, id: presentationID)
                            || controller.phase != .loaded
                        )
                        .accessibilityLabel(
                          "Mark notification \(entry.subject.isEmpty ? entry.id : entry.subject) as read"
                        )
                        .accessibilityIdentifier("notifications.dismiss.row.\(entry.id)")
                    }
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
            .disabled(!available || controller.phase == .loading || dismissal.busy)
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
    .confirmationDialog(
      "Mark this notification as read?",
      isPresented: Binding(
        get: { available && dismissal.confirmation(id: presentationID) != nil },
        set: { if !$0 { dismissal.dismissConfirmation(id: presentationID) } }
      ), titleVisibility: .visible, presenting: dismissal.confirmation(id: presentationID)
    ) { confirmation in
      Button("Mark as read") {
        guard available else {
          close()
          return
        }
        if dismissal.confirm(confirmation.id, id: presentationID) != nil { controller.cancel() }
      }
      .accessibilityIdentifier("notifications.dismiss.confirm")
      Button("Cancel", role: .cancel) { dismissal.dismissConfirmation(id: presentationID) }
    } message: { confirmation in
      Text(
        verbatim:
          "Account: \(context.account.displayName)\nServer: \(context.account.server.host ?? "")\nUser: \(context.account.username)\nNotification: \(confirmation.record.subject.isEmpty ? "Notification" : confirmation.record.subject)\nID: \(confirmation.record.id)\n\(confirmation.record.message)\nThis changes only the inbox notice, not the underlying share or file."
      )
    }
    .task(id: scenePhase) {
      guard !Task.isCancelled else { return }
      guard store.notificationsContextIsCurrent(context) else {
        close()
        return
      }
      if scenePhase == .active && controller.phase == .idle {
        controller.enterActiveScene()
        readInbox(reconcile: false)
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
    .onDisappear {
      dismissal.close(id: presentationID)
      controller.invalidate()
    }
  }

  private func refresh() {
    guard !dismissal.busy else { return }
    readInbox(reconcile: true)
  }

  private func readInbox(reconcile: Bool) {
    guard available, controller.sceneIsActive, controller.phase != .loading else { return }
    do {
      let reader = controller
      let writeServices = try store.notificationDismissalServices(
        context: context, sceneIsActive: { reader.sceneIsActive })
      dismissal.present(id: presentationID, using: writeServices)
      dismissal.willRefresh(id: presentationID)
      let boundary = dismissal.inventoryBoundary
      let writer = dismissal
      let id = presentationID
      let services = try store.notificationsServices(
        context: context, sceneIsActive: { reader.sceneIsActive })
      controller.load(using: services) { rows in
        writer.observed(rows, id: id, boundary: boundary, reconcile: reconcile)
      }
    } catch {
      guard available else {
        close()
        return
      }
      controller.openingFailed(error)
    }
  }

  private func close() {
    dismissal.close(id: presentationID)
    controller.invalidate()
    dismiss()
  }
}
