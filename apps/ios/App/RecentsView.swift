import RaiunCore
import SwiftUI

struct RecentsView: View {
  let context: AccountSearchContext
  let showsClose: Bool
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore

  init(
    context: AccountSearchContext, showsClose: Bool = true, onLocated: @escaping () -> Void
  ) {
    self.context = context
    self.showsClose = showsClose
    self.onLocated = onLocated
  }

  var body: some View {
    RecentsContent(
      context: context, model: store.recents, showsClose: showsClose, onLocated: onLocated)
  }
}

private struct RecentsContent: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dynamicTypeSize) private var textSize
  let context: AccountSearchContext
  @ObservedObject var model: RecentsModel
  let showsClose: Bool
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  private var fileDisplayPreferences = BrowserFileDisplayPreferences()
  @State private var query = ""
  @State private var searchPresented = false
  @State private var actionTask: Task<Void, Never>?
  @State private var actionID = UUID()

  init(
    context: AccountSearchContext, model: RecentsModel, showsClose: Bool,
    onLocated: @escaping () -> Void
  ) {
    self.context = context
    self.model = model
    self.showsClose = showsClose
    self.onLocated = onLocated
  }

  private var available: Bool { store.searchContextIsCurrent(context) }
  private var fileDisplay: BrowserFileDisplay { fileDisplayPreferences.options }

  @ViewBuilder var body: some View {
    if showsClose {
      NavigationStack { content }
    } else {
      content
    }
  }

  private var content: some View {
    List {
      Section {
        Text(context.account.displayName).font(.headline)
          .fixedSize(horizontal: false, vertical: true)
        Text(context.account.server.host ?? "").font(.caption)
          .foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityLabel("Server: \(context.account.server.host ?? "")")
      } footer: {
        Text("Recently opened files on this device. Removing an entry leaves the file unchanged.")
          .font(.caption).foregroundStyle(theme.mutedText)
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
              Text(failure).fixedSize(horizontal: false, vertical: true)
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
              .foregroundStyle(theme.mutedText)
          }
        }
        let nameQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchingEntries = model.entries.filter {
          fileDisplay.includes(name: $0.name, matching: nameQuery)
        }
        if model.loaded && !model.entries.isEmpty && matchingEntries.isEmpty {
          Section {
            Text("No matching files")
              .accessibilityIdentifier("recents.no-matches")
          }
        }
        if fileDisplayPreferences.layout == .tiles && !matchingEntries.isEmpty {
          Section {
            LazyVGrid(
              columns: textSize.isAccessibilitySize
                ? [GridItem(.flexible())]
                : [GridItem(.adaptive(minimum: 150), spacing: 12)],
              spacing: 12
            ) {
              ForEach(matchingEntries, id: \.self) { entry in recentTile(entry) }
            }
            .padding(.vertical, 8)
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
          }
        } else {
          ForEach(matchingEntries, id: \.self) { entry in recentListRow(entry) }
        }
      }
    }
    .navigationTitle("Recents")
    .toolbar {
      if available && model.loaded && !model.entries.isEmpty {
        ToolbarItem(placement: .topBarTrailing) {
          let next = fileDisplayPreferences.layout.next
          Button(next.title, systemImage: next.image) { fileDisplayPreferences.layout = next }
            .accessibilityValue(Text(fileDisplayPreferences.layout.title))
            .accessibilityIdentifier("recents.view-toggle")
            .disabled(model.busy)
        }
      }
    }
    .searchable(
      text: $query, isPresented: $searchPresented,
      placement: .navigationBarDrawer(displayMode: .always), prompt: "Name"
    )
    .onChange(of: context.id) { _, _ in clearSearch() }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { clearSearch() }
    }
    .safeAreaInset(edge: .bottom) {
      if showsClose {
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
    }
    .task(id: context.id) { await store.loadRecents(context: context) }
    .refreshable {
      if available && !model.busy { await store.loadRecents(context: context) }
    }
    .onChange(of: available) { _, current in
      if !current {
        clearSearch()
        actionTask?.cancel()
      }
    }
    .onDisappear {
      clearSearch()
      actionTask?.cancel()
    }
  }

  private func clearSearch() {
    query = ""
    searchPresented = false
  }

  @ViewBuilder private func recentListRow(_ entry: RecentFileLocator) -> some View {
    HStack(spacing: 4) {
      Button {
        show(entry)
      } label: {
        HStack(spacing: 8) {
          Image(systemName: "clock").accessibilityHidden(true)
          VStack(alignment: .leading, spacing: fileDisplayPreferences.layout == .condensed ? 1 : 4)
          {
            Text(fileDisplay.name(entry.name, isFolder: false)).foregroundStyle(.primary)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityLabel(Text(verbatim: entry.name))
            openedDate(entry)
            Text("Show in folder").font(.caption).foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(model.busy)
      .contextMenu { removeAction(entry) }
      rowActions(entry)
    }
  }

  private func recentTile(_ entry: RecentFileLocator) -> some View {
    HStack(alignment: .top, spacing: 4) {
      Button {
        show(entry)
      } label: {
        VStack(alignment: .leading, spacing: 6) {
          Image(systemName: "doc.text")
            .font(.title2)
            .foregroundStyle(theme.fileIcon)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .center)
            .accessibilityHidden(true)
          Text(fileDisplay.name(entry.name, isFolder: false))
            .foregroundStyle(.primary)
            .lineLimit(textSize.isAccessibilitySize ? nil : 3)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(Text(verbatim: entry.name))
          openedDate(entry)
          Text("Show in folder").font(.caption).foregroundStyle(theme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(model.busy)
      .contextMenu { removeAction(entry) }
      rowActions(entry)
    }
    .padding(12)
    .frame(maxWidth: .infinity, minHeight: 164, alignment: .topLeading)
    .background(theme.surface, in: RoundedRectangle(cornerRadius: 14))
  }

  private func openedDate(_ entry: RecentFileLocator) -> some View {
    Text(entry.openedAt.formatted(date: .abbreviated, time: .shortened))
      .font(.caption).foregroundStyle(theme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func rowActions(_ entry: RecentFileLocator) -> some View {
    Menu {
      removeAction(entry)
    } label: {
      Image(systemName: "ellipsis")
        .font(.body.weight(.semibold))
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .accessibilityLabel("Actions")
    .accessibilityIdentifier("recents.row.actions")
    .disabled(model.busy)
  }

  @ViewBuilder private func removeAction(_ entry: RecentFileLocator) -> some View {
    Button("Remove from Recents", systemImage: "minus.circle") {
      start { await store.forgetRecent(entry, context: context) }
    }
    .disabled(model.busy)
  }

  private func show(_ entry: RecentFileLocator) {
    start {
      if await store.showRecent(entry, context: context) {
        onLocated()
        if showsClose { dismiss() }
      }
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
