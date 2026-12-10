import Foundation
import RaiunCore
import SwiftUI

struct ItemActivitiesView: View {
  @Environment(\.raiunTheme) private var theme
  let context: FileActionsTarget
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @State private var phase = Phase.idle
  @State private var checkID: UUID?

  private enum Phase {
    case idle, checking, cancelled
    case loaded([ItemActivity])
    case failed(String)
  }

  private var current: Bool { !store.isUITest && context.isCurrent(in: store) }
  private var ready: Bool { current && scenePhase == .active }

  var body: some View {
    NavigationStack {
      List {
        if ready {
          Section {
            Text(verbatim: context.item.name).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.session.account.displayName).font(.body)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.session.account.server.host ?? "")
              .font(.caption).foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
            Text("Space: \(context.space.name)").font(.body)
              .fixedSize(horizontal: false, vertical: true)
          }
          Section("Recent activity") {
            switch phase {
            case .idle:
              EmptyView()
            case .checking:
              ProgressView("Checking activity…")
              Button("Cancel check", role: .cancel) {
                checkID = nil
                phase = .cancelled
              }
            case .cancelled:
              Text("Check cancelled. Use Refresh to check again.")
                .fixedSize(horizontal: false, vertical: true)
            case .failed(let message):
              Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
            case .loaded(let activity):
              if activity.isEmpty {
                Text("The server reported no recent activity for this item.")
                  .fixedSize(horizontal: false, vertical: true)
              }
              ForEach(activity, id: \.key) { entry in
                VStack(alignment: .leading, spacing: 4) {
                  Text(verbatim: entry.message)
                  Text(entry.recordedAt, format: .dateTime.year().month().day().hour().minute())
                    .font(.caption).foregroundStyle(theme.mutedText)
                }
                .fixedSize(horizontal: false, vertical: true)
              }
            }
          }
        }
      }
      .opaqueNavigationBarOnModernIOS()
      .navigationTitle("Activity")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
            .disabled(!ready || checkID != nil)
        }
      }
      .safeAreaInset(edge: .bottom) {
        Button(action: close) {
          Text("Close").fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.borderedProminent).tint(Color(uiColor: .label))
        .padding().background(.bar)
      }
    }
    .task(id: scenePhase) {
      if case .idle = phase, ready { refresh() }
    }
    .task(id: checkID) { [checkID] in
      if let checkID { await load(checkID) }
    }
    .onChange(of: scenePhase) { _, current in
      if current != .active { close() }
    }
    .onChange(of: current) { _, available in
      if !available { close() }
    }
    .onDisappear { clear() }
  }

  private func refresh() {
    guard ready, checkID == nil else { return }
    phase = .checking
    checkID = UUID()
  }

  private func load(_ id: UUID) async {
    guard ready, checkID == id, !Task.isCancelled else { return }
    do {
      let rows = try await store.itemActivities(context)
      guard ready, checkID == id, !Task.isCancelled else { return }
      phase = .loaded(rows)
      checkID = nil
    } catch {
      guard ready, checkID == id, !Task.isCancelled else { return }
      switch error {
      case is CancellationError:
        phase = .cancelled
      case let unavailable as ItemActivitiesError:
        phase = .failed(unavailable.localizedDescription)
      case let cloud as CloudError where cloud == .http(403):
        phase = .failed("The server denied access to activity for this item.")
      default:
        phase = .failed("Activity could not be checked. Try Refresh.")
      }
      checkID = nil
    }
  }

  private func clear() {
    checkID = nil
    phase = .idle
  }

  private func close() {
    clear()
    dismiss()
  }
}

extension AppStore {
  func itemActivities(_ context: FileActionsTarget) async throws -> [ItemActivity] {
    guard !isUITest, context.isCurrent(in: self) else { throw CancellationError() }
    let account = context.session.account
    let authorization = try await credential(account)
    guard context.isCurrent(in: self) else { throw CancellationError() }
    let client = ItemActivitiesClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    let (item, space) = (context.item, context.space)
    let rows = try await checkedSearchResult(context: context.session) {
      try await client.list(for: item, in: space, credential: authorization)
    }
    guard context.isCurrent(in: self) else { throw CancellationError() }
    return rows
  }
}
