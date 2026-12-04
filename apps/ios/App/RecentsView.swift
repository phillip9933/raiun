import RaiunCore
import SwiftUI

struct RecentsView: View {
  let context: AccountSearchContext
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore

  var body: some View {
    RecentsContent(context: context, model: store.recents, onLocated: onLocated)
  }
}

private struct RecentsContent: View {
  let context: AccountSearchContext
  @ObservedObject var model: RecentsModel
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @State private var actionTask: Task<Void, Never>?
  @State private var actionID = UUID()

  private var available: Bool { store.searchContextIsCurrent(context) }

  var body: some View {
    NavigationStack {
      List {
        Section {
          Text(context.account.displayName).font(.headline)
            .fixedSize(horizontal: false, vertical: true)
          Text(context.account.server.host ?? "").font(.caption)
            .foregroundStyle(RaiunTheme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Server: \(context.account.server.host ?? "")")
        } footer: {
          Text("Recently opened files on this device. Removing an entry leaves the file unchanged.")
            .font(.caption).foregroundStyle(RaiunTheme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
        }
        if !available {
          Text("This account or folder changed. Close Recents and open it again.")
        } else {
          if model.busy { ProgressView("Opening Recents…") }
          if let failure = model.failure {
            Section {
              HStack(alignment: .firstTextBaseline) {
                Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                Text(failure).font(.body).fixedSize(horizontal: false, vertical: true)
                  .accessibilityIdentifier("recents.error")
              }
              if model.canRetryFailure {
                Button {
                  reload()
                } label: {
                  Text("Try again").font(.body).fixedSize(horizontal: false, vertical: true)
                }.disabled(model.busy)
              }
            }
          }
          if model.loaded && model.entries.isEmpty {
            Section {
              Text("No recent files").accessibilityIdentifier("recents.empty")
              Text("Open a supported saved file to add it to Recents.")
                .foregroundStyle(RaiunTheme.mutedText)
            }
          }
          ForEach(model.entries, id: \.self) { entry in
            Button {
              start {
                if await store.showRecent(entry, context: context) {
                  onLocated()
                  dismiss()
                }
              }
            } label: {
              HStack {
                Image(systemName: "clock").accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                  Text(entry.name).font(.body).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                  Text(entry.openedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(RaiunTheme.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
                  Text("Show in folder").font(.caption).foregroundStyle(RaiunTheme.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
                }
              }.frame(minHeight: 48)
            }
            .disabled(model.busy)
            .contextMenu {
              Button("Remove from Recents", systemImage: "minus.circle") {
                start { await store.forgetRecent(entry, context: context) }
              }.disabled(model.busy)
            }
          }
        }
      }
      .navigationTitle("Recents")
      .safeAreaInset(edge: .bottom) {
        Button {
          actionTask?.cancel()
          dismiss()
        } label: {
          Text("Close").font(.body).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(uiColor: .label))
        .accessibilityIdentifier("recents.close")
        .padding()
        .background(.bar)
      }
      .task(id: context.id) { await store.loadRecents(context: context) }
      .refreshable {
        if available && !model.busy { await store.loadRecents(context: context) }
      }
      .onChange(of: available) { _, current in if !current { actionTask?.cancel() } }
      .onDisappear { actionTask?.cancel() }
    }
  }

  private func reload() {
    start { await store.loadRecents(context: context) }
  }

  private func start(_ operation: @escaping @MainActor () async -> Void) {
    actionTask?.cancel()
    let ticket = UUID()
    actionID = ticket
    actionTask = Task {
      await operation()
      if actionID == ticket { actionTask = nil }
    }
  }
}
