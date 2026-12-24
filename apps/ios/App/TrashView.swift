import Foundation
import RaiunCore
import SwiftUI

struct TrashView: View {
  @Environment(\.raiunTheme) private var theme
  let context: TrashContext
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  private let closePage: (@MainActor () -> Void)?
  @Environment(\.scenePhase) private var scenePhase
  @StateObject private var controller: TrashController
  @State private var path: [Data] = []
  @State private var openingFailure: String?
  @State private var purgeState: TrashPurgeCoordinator.State = .ready
  @State private var selectingDeletedItems = false
  @State private var selectedDeletionIDs: Set<Data> = []
  @State private var batchReview: TrashBatchPurgeSelection?
  @State private var batchFailure: String?
  #if DEBUG
    private let testServices: (@MainActor () throws -> TrashServices)?
    private let initialTaskObserved: (@MainActor (ScenePhase) -> Void)?
  #endif

  @MainActor
  init(context: TrashContext, closePage: (@MainActor () -> Void)? = nil) {
    self.context = context
    self.closePage = closePage
    _controller = StateObject(wrappedValue: TrashController())
    #if DEBUG
      testServices = nil
      initialTaskObserved = nil
    #endif
  }

  #if DEBUG
    // DEV-LIMIT(IOS-018): Hosted lifecycle tests observe the real view/controller only.
    @MainActor
    init(
      context: TrashContext, testController: TrashController,
      testServices: @escaping @MainActor () throws -> TrashServices,
      initialTaskObserved: @escaping @MainActor (ScenePhase) -> Void
    ) {
      precondition(testController.phase == .idle, "RaiunTrashViewHostedTest-v1")
      closePage = nil
      self.context = context
      _controller = StateObject(wrappedValue: testController)
      self.testServices = testServices
      self.initialTaskObserved = initialTaskObserved
    }
  #endif

  private var available: Bool {
    scenePhase == .active && controller.phase != .unavailable
      && store.trashContextIsCurrent(context)
  }

  private var canSelectDeletedItems: Bool {
    available && path.isEmpty && !store.isUITest && controller.phase == .loaded
      && purgeState == .ready && controller.listing?.entries.isEmpty == false
  }

  var body: some View {
    NavigationStack(path: $path) {
      List {
        if available {
          TrashScopeSection(
            context: context, checkedSpace: controller.listing?.space, usesMenuSurface: true)
          Section {
            Text(
              store.isUITest
                ? "Read-only list. Restore and permanent deletion are not available here."
                : "Open item details or choose Select items to review permanent deletion."
            )
            .font(.body).fixedSize(horizontal: false, vertical: true)
            .raiunSettingsRowSurface()
          }
          if let status = batchFailure ?? purgeState.message {
            Section {
              Text(verbatim: status).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("trash.purge-status")
                .raiunSettingsRowSurface()
            }
          }
          if controller.phase == .loading {
            Section {
              ProgressView("Loading deleted files…")
                .raiunSettingsRowSurface()
              Button("Cancel loading") { controller.cancel() }
                .accessibilityIdentifier("trash.cancel")
                .raiunSettingsRowSurface()
            }
          } else if let failure = openingFailure ?? controller.failure {
            Section {
              Text(verbatim: failure).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("trash.error")
                .raiunSettingsRowSurface()
            }
          } else if controller.phase == .cancelled && purgeState == .ready {
            Text("Loading cancelled. Use Refresh to check again.")
              .accessibilityIdentifier("trash.cancelled")
              .raiunSettingsRowSurface()
          } else if let listing = controller.listing {
            Section {
              PreferredSizeNotice(
                text: String(localized: "Deleted items when last checked"),
                identifier: "trash.inventory-heading", textStyle: .headline
              )
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityAddTraits(.isHeader)
              .raiunSettingsRowSurface()
              if listing.entries.isEmpty {
                Text("No deleted files were reported when this Space was checked.")
                  .fixedSize(horizontal: false, vertical: true)
                  .accessibilityIdentifier("trash.empty")
                  .raiunSettingsRowSurface()
              }
              if selectingDeletedItems {
                if listing.entries.count > TrashPurgeCoordinator.maximumBatchItems {
                  Text("Select up to \(TrashPurgeCoordinator.maximumBatchItems) items.")
                    .font(.caption).foregroundStyle(theme.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
                    .raiunSettingsRowSurface()
                }
                if selectedDeletionIDs.isEmpty {
                  Button {
                    guard canSelectDeletedItems, selectingDeletedItems,
                      batchReview == nil, let current = controller.listing
                    else { return }
                    selectedDeletionIDs = Set(
                      current.entries.prefix(TrashPurgeCoordinator.maximumBatchItems)
                        .map { Data($0.id.utf8) })
                  } label: {
                    if listing.entries.count <= TrashPurgeCoordinator.maximumBatchItems {
                      Text("Select all")
                    } else {
                      Text("Select the first \(TrashPurgeCoordinator.maximumBatchItems) items")
                    }
                  }
                  .accessibilityIdentifier("trash.select-batch")
                  .raiunSettingsRowSurface()
                } else {
                  Button("Clear selection") { selectedDeletionIDs.removeAll() }
                    .accessibilityIdentifier("trash.clear-selection")
                    .raiunSettingsRowSurface()
                }
              }
              ForEach(listing.entries.map(TrashDisplayRow.init)) { row in
                if selectingDeletedItems {
                  let selected = selectedDeletionIDs.contains(row.id)
                  Button {
                    toggleDeletionSelection(row.id)
                  } label: {
                    HStack {
                      Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .accessibilityHidden(true)
                      TrashRowSummary(entry: row.entry)
                    }
                  }
                  .disabled(
                    !selected
                      && selectedDeletionIDs.count >= TrashPurgeCoordinator.maximumBatchItems
                  )
                  .accessibilityAddTraits(selected ? .isSelected : [])
                  .raiunSettingsRowSurface()
                } else {
                  NavigationLink(value: row.id) {
                    TrashRowSummary(entry: row.entry)
                  }
                  .raiunSettingsRowSurface()
                }
              }
            }
          }
        } else {
          Text(AccountTrashError.unavailable.localizedDescription)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("trash.unavailable")
        }
      }
      .accessibilityIdentifier("trash.list")
      .scrollContentBackground(.hidden)
      .background {
        if available { RaiunSettingsBackground() } else { theme.canvas }
      }
      .safeAreaInset(edge: .bottom) {
        if path.isEmpty {
          if selectingDeletedItems {
            Button("Review permanent deletion", action: reviewSelectedDeletion)
              .font(.body).fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, minHeight: 48)
              .buttonStyle(.bordered)
              .disabled(!canSelectDeletedItems || selectedDeletionIDs.isEmpty)
              .accessibilityIdentifier("trash.batch-review")
              .padding().background(.bar)
          } else {
            TrashCloseButton(action: close)
          }
        }
      }
      .navigationTitle("Deleted files")
      .navigationBarTitleDisplayMode(.inline)
      .opaqueNavigationBarOnModernIOS()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          if selectingDeletedItems {
            Button("Cancel") { clearDeletionSelection() }
          } else if canSelectDeletedItems {
            Button("Select items") {
              batchFailure = nil
              selectingDeletedItems = true
            }
            .accessibilityIdentifier("trash.batch-select")
          }
        }
        ToolbarItem(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
            .disabled(!available || controller.phase == .loading || purgeState.isRunning)
            .accessibilityIdentifier("trash.refresh")
        }
      }
      .navigationDestination(for: Data.self) { identity in
        TrashDetailsView(context: context, identity: identity, controller: controller, close: close)
      }
    }
    .sheet(item: $batchReview) { selection in
      TrashBatchPurgeConfirmation(
        selection: selection,
        available: canSelectDeletedItems && batchReview?.id == selection.id,
        confirm: { confirmSelectedDeletion(selection) },
        cancel: { if batchReview?.id == selection.id { batchReview = nil } })
    }
    .onReceive(store.trashPurges.$revision) { _ in
      purgeState = store.trashPurges.state(for: context)
      if purgeState != .ready {
        clearDeletionSelection()
        path.removeAll()
        controller.cancel()
      }
    }
    .task(id: scenePhase) {
      #if DEBUG
        initialTaskObserved?(scenePhase)
      #endif
      guard store.trashContextIsCurrent(context) else {
        close()
        return
      }
      // Initial inactive rendering must not consume the one idle load opportunity.
      if available && controller.phase == .idle && openingFailure == nil { refresh() }
    }
    .onChange(of: controller.phase) { _, phase in
      if phase != .loaded { clearDeletionSelection() }
      if phase == .unavailable || phase == .loading { path.removeAll() }
    }
    .onChange(of: store.trashContextIsCurrent(context)) { _, current in
      if !current { invalidate() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active {
        close()
      }
    }
    .onDisappear { invalidate() }
  }

  private func refresh() {
    guard available, controller.phase != .loading, !purgeState.isRunning else { return }
    path.removeAll()
    clearDeletionSelection()
    batchFailure = nil
    openingFailure = nil
    do {
      let services: TrashServices
      #if DEBUG
        if let testServices {
          guard store.isUITest else { throw AccountTrashError.sampleAccount }
          let candidate = try testServices()
          guard candidate.context.id == context.id, store.trashContextIsCurrent(context) else {
            throw AccountTrashError.unavailable
          }
          services = candidate
        } else if store.isUITest,
          let fixture = try TrashUITestFixture.services(store: store, context: context)
        {
          services = fixture
        } else {
          services = try store.trashServices(context: context)
        }
      #else
        services = try store.trashServices(context: context)
      #endif
      controller.load(using: services)
    } catch let error as AccountTrashError {
      openingFailure = error.localizedDescription
    } catch {
      openingFailure = "Deleted files could not be checked. Close this screen and try again."
    }
  }

  private func invalidate() {
    store.trashPurges.cancel(context: context)
    controller.invalidate()
    openingFailure = nil
    batchFailure = nil
    path.removeAll()
    clearDeletionSelection()
  }

  private func toggleDeletionSelection(_ id: Data) {
    guard canSelectDeletedItems, selectingDeletedItems else { return }
    if selectedDeletionIDs.remove(id) == nil,
      selectedDeletionIDs.count < TrashPurgeCoordinator.maximumBatchItems
    {
      selectedDeletionIDs.insert(id)
    }
  }

  private func reviewSelectedDeletion() {
    guard canSelectDeletedItems, let listing = controller.listing else { return }
    let entries = listing.entries.filter { selectedDeletionIDs.contains(Data($0.id.utf8)) }
    guard !entries.isEmpty, entries.count == selectedDeletionIDs.count else { return }
    batchFailure = nil
    batchReview = TrashBatchPurgeSelection(context: context, listing: listing, entries: entries)
  }

  private func confirmSelectedDeletion(_ selection: TrashBatchPurgeSelection) {
    guard canSelectDeletedItems, batchReview?.id == selection.id else {
      clearDeletionSelection()
      return
    }
    do {
      try store.permanentlyDeleteTrash(
        selection.entries, listing: selection.listing, context: context)
      clearDeletionSelection()
    } catch {
      clearDeletionSelection()
      batchFailure =
        (error as? AccountTrashPurgeError)?.localizedDescription
        ?? (error as? AccountTrashError)?.localizedDescription
        ?? String(
          localized:
            "Permanent deletion could not start. Refresh Deleted files before trying again.")
    }
  }

  private func clearDeletionSelection() {
    selectingDeletedItems = false
    selectedDeletionIDs.removeAll()
    batchReview = nil
  }

  private func close() {
    invalidate()
    if let closePage { closePage() } else { dismiss() }
  }
}

private struct TrashCloseButton: View {
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Text("Close").font(.body).fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(Color(uiColor: .systemBackground))
        .frame(maxWidth: .infinity, minHeight: 48)
    }
    .buttonStyle(.borderedProminent).tint(Color(uiColor: .label))
    .accessibilityIdentifier("trash.close")
    .padding().background(.bar)
  }
}

private struct TrashDisplayRow: Identifiable {
  let entry: TrashEntry
  var id: Data { Data(entry.id.utf8) }
}

private struct TrashRowSummary: View {
  let entry: TrashEntry

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      PreferredSizeNotice(text: entry.name, identifier: "")
      PreferredSizeNotice(
        text: entry.isFolder ? String(localized: "Folder") : String(localized: "File"),
        identifier: "", textStyle: .caption1)
      PreferredSizeNotice(
        text: TrashMetadata.encryption(entry), identifier: "", textStyle: .caption1)
      if let location = entry.originalPath {
        PreferredSizeNotice(
          text: "Original location: \(location)", identifier: "", textStyle: .caption1)
      }
    }
    // The name and original path distinguish otherwise identical deleted items.
    // Let the row grow with the user's text size, including inside a NavigationLink.
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct TrashScopeSection: View {
  @Environment(\.raiunTheme) private var theme
  let context: TrashContext
  let checkedSpace: CloudSpace?
  var usesMenuSurface = false

  var body: some View {
    Section {
      if usesMenuSurface {
        scope.raiunSettingsRowSurface()
      } else {
        scope
      }
    }
  }

  private var scope: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(verbatim: context.session.account.displayName).font(.headline)
      Text(verbatim: "Server: \(context.session.account.server.host ?? "")")
        .font(.caption).foregroundStyle(theme.mutedText)
      Text(verbatim: "Space: \(checkedSpace?.name ?? context.space.name)").font(.body)
    }
    .fixedSize(horizontal: false, vertical: true)
  }
}

private struct TrashDetailsView: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dynamicTypeSize) private var textSize
  let context: TrashContext
  let identity: Data
  @ObservedObject var controller: TrashController
  let close: () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var purgeSelection: TrashPurgeSelection?
  @State private var purgeFailure: String?
  @State private var restoreCheck: UUID?
  @State private var restoreReview: TrashRestoreReview?
  @State private var restoreFailed = false

  private var entry: TrashEntry? {
    guard scenePhase == .active, controller.phase == .loaded,
      store.trashContextIsCurrent(context)
    else { return nil }
    return controller.listing?.entries.first { Data($0.id.utf8) == identity }
  }

  var body: some View {
    VStack(spacing: 0) {
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          if let entry {
            value("Account", context.session.account.displayName)
            value(
              "Server", context.session.account.server.host ?? "",
              spokenLabel: "Server: \(context.session.account.server.host ?? "")")
            value("Space", controller.listing?.space.name ?? context.space.name)
            value("Name", entry.name, stacked: true)
            value("Kind", entry.isFolder ? "Folder" : "File")
            value(
              "Original location", entry.originalPath ?? "Original location unknown", stacked: true)
            value(
              "Size",
              entry.size.map {
                $0 == 0
                  ? "0 bytes" : ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
              } ?? "Size unknown")
            VStack(alignment: .leading, spacing: 4) {
              Text("Deleted").font(.caption).foregroundStyle(.primary)
              if let date = entry.deletedAt {
                Text(date, format: .dateTime.year().month().day().hour().minute())
              } else {
                Text("Deletion time unknown")
              }
            }
            value("Encryption", TrashMetadata.encryption(entry))
            if !store.isUITest, let listing = controller.listing {
              if TrashRestoreClient.canOffer(entry) {
                restoreControls(listing: listing)
              }
              Button(role: .destructive) {
                guard store.trashPurges.state(for: context) == .ready else { return }
                purgeFailure = nil
                purgeSelection = TrashPurgeSelection(
                  context: context, listing: listing, entry: entry)
              } label: {
                Label("Delete permanently…", systemImage: "trash")
                  .foregroundStyle(Color(uiColor: .label))
                  .frame(minHeight: 48)
              }.disabled(
                store.trashPurges.state(for: context) != .ready || restoreCheck != nil
                  || restoreReview != nil
              )
              .accessibilityIdentifier("trash.purge-open")
            }
            if let purgeFailure {
              Text(verbatim: purgeFailure).fixedSize(horizontal: false, vertical: true)
            }
          } else {
            Text(AccountTrashError.unavailable.localizedDescription)
              .accessibilityIdentifier("trash.detail-unavailable")
          }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading).padding()
      }
      .accessibilityIdentifier("trash.details")
      .clipped()
      .background {
        if entry != nil { RaiunSettingsBackground() } else { theme.canvas }
      }
      TrashCloseButton(action: close)
    }
    .navigationTitle("Deleted item")
    .opaqueNavigationBarOnModernIOS()
    .task(id: restoreCheck) {
      guard let check = restoreCheck else { return }
      defer { if restoreCheck == check { restoreCheck = nil } }
      guard let scene = sceneID, let entry, let listing = controller.listing else { return }
      do {
        let review = try await store.prepareRestore(
          entry, listing: listing, context: context, scene: scene)
        guard restoreCheck == check, scene == sceneID, !Task.isCancelled, self.entry != nil
        else { return }
        restoreReview = review
      } catch {
        if restoreCheck == check, !Task.isCancelled { restoreFailed = true }
      }
    }
    .onDisappear { cancelRestore() }
    .onChange(of: sceneID) { _, _ in cancelRestore() }
    .sheet(item: $purgeSelection) { selection in
      TrashPurgeConfirmation(
        selection: selection,
        available: entry != nil && store.trashPurges.state(for: context) == .ready,
        confirm: { confirmPurge(selection) },
        cancel: { if purgeSelection?.id == selection.id { purgeSelection = nil } })
    }
    .onChange(of: controller.phase) { _, phase in
      if phase != .loaded {
        cancelRestore()
        purgeSelection = nil
        purgeFailure = nil
      }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active {
        cancelRestore()
        purgeSelection = nil
        purgeFailure = nil
      }
    }
  }

  private func cancelRestore() {
    restoreCheck = nil
    restoreReview = nil
    restoreFailed = false
  }

  @ViewBuilder private func restoreControls(listing: TrashListing) -> some View {
    if let review = restoreReview {
      GroupBox {
        VStack(alignment: .leading, spacing: 12) {
          Text("Restore in the original folder with this name?").font(.headline)
          Text(verbatim: review.offer.filename)
          Text("A file created with this exact name during the restore could still be overwritten.")
            .font(.footnote)
          Button("Confirm restore") {
            guard let current = restoreReview, current.revision == review.revision,
              current.offer.id == review.offer.id, entry != nil, scenePhase == .active, let sceneID
            else { return }
            restoreReview = nil
            do {
              try store.restoreTrash(current, listing: listing, context: context, scene: sceneID)
            } catch {
              restoreFailed = true
            }
          }
          .buttonStyle(.borderedProminent)
          .accessibilityIdentifier("trash.restore.confirm")
          Button("Cancel", role: .cancel) { cancelRestore() }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    } else if restoreCheck != nil {
      ProgressView("Checking the original folder…")
      Button("Cancel", role: .cancel) { cancelRestore() }
    } else {
      Button("Restore with a unique name", systemImage: "arrow.uturn.backward") {
        guard entry != nil, purgeSelection == nil, restoreCheck == nil else { return }
        purgeFailure = nil
        restoreFailed = false
        restoreCheck = UUID()
      }
      .buttonStyle(.bordered)
      .disabled(sceneID == nil || store.trashPurges.state(for: context) != .ready)
      .accessibilityIdentifier("trash.restore.review")
      if restoreFailed {
        Text(
          "Couldn’t verify this file or its original folder. Refresh Deleted files and check your access."
        )
      }
    }
  }

  private func confirmPurge(_ selection: TrashPurgeSelection) {
    guard purgeSelection?.id == selection.id, scenePhase == .active, entry != nil,
      store.trashContextIsCurrent(context), !store.isUITest
    else {
      purgeSelection = nil
      return
    }
    do {
      try store.permanentlyDeleteTrash(
        selection.entry, listing: selection.listing, context: context)
      purgeSelection = nil
    } catch {
      purgeSelection = nil
      purgeFailure =
        (error as? AccountTrashPurgeError)?.localizedDescription
        ?? (error as? AccountTrashError)?.localizedDescription
        ?? "Permanent deletion could not start. Refresh Deleted files before trying again."
    }
  }

  private func value(
    _ title: String, _ value: String, spokenLabel: String? = nil, stacked: Bool = false
  ) -> some View {
    // Keep the same two accessible elements as text grows. Only their layout changes.
    let vertical = stacked || textSize > .xLarge
    let layout =
      vertical
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
      : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
    return layout {
      Text(verbatim: title).font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
      Text(verbatim: value).font(.body)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: vertical ? .leading : .trailing)
        .accessibilityLabel(Text(verbatim: spokenLabel ?? value))
    }
  }
}

private enum TrashMetadata {
  static func encryption(_ entry: TrashEntry) -> String {
    entry.encryption == .encrypted ? "Encrypted item" : "Encryption status unknown"
  }
}
