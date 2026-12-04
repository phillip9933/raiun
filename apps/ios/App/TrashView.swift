import Foundation
import RaiunCore
import SwiftUI

struct TrashView: View {
  let context: TrashContext
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @StateObject private var controller: TrashController
  @State private var path: [Data] = []
  @State private var openingFailure: String?
  #if DEBUG
    private let testServices: (@MainActor () throws -> TrashServices)?
    private let initialTaskObserved: (@MainActor (ScenePhase) -> Void)?
  #endif

  @MainActor
  init(context: TrashContext) {
    self.context = context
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

  var body: some View {
    NavigationStack(path: $path) {
      List {
        if available {
          TrashScopeSection(context: context, checkedSpace: controller.listing?.space)
          Section {
            Text("Read-only list. Restore and permanent deletion are not available here.")
              .font(.body).fixedSize(horizontal: false, vertical: true)
          }
          if controller.phase == .loading {
            Section {
              ProgressView("Loading deleted files…")
              Button("Cancel loading") { controller.cancel() }
                .accessibilityIdentifier("trash.cancel")
            }
          } else if let failure = openingFailure ?? controller.failure {
            Section {
              Text(verbatim: failure).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("trash.error")
            }
          } else if controller.phase == .cancelled {
            Text("Loading cancelled. Use Refresh to check again.")
              .accessibilityIdentifier("trash.cancelled")
          } else if let listing = controller.listing {
            Section {
              if listing.entries.isEmpty {
                Text("No deleted files were reported when this Space was checked.")
                  .fixedSize(horizontal: false, vertical: true)
                  .accessibilityIdentifier("trash.empty")
              }
              ForEach(listing.entries.map(TrashDisplayRow.init)) { row in
                NavigationLink(value: row.id) {
                  VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: row.entry.name).font(.body)
                      .lineLimit(2).truncationMode(.middle)
                    Text(row.entry.isFolder ? "Folder" : "File")
                      .font(.caption).foregroundStyle(RaiunTheme.mutedText)
                    Text(verbatim: TrashMetadata.encryption(row.entry))
                      .font(.caption).foregroundStyle(RaiunTheme.mutedText)
                    if let location = row.entry.originalPath {
                      Text(verbatim: "Original location: \(location)")
                        .font(.caption).foregroundStyle(RaiunTheme.mutedText)
                        .lineLimit(2).truncationMode(.middle)
                    }
                  }
                }
              }
            } header: {
              Text("Deleted items when last checked")
                .font(.headline).foregroundStyle(Color(uiColor: .label))
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        } else {
          Text(AccountTrashError.unavailable.localizedDescription)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("trash.unavailable")
        }
      }
      .accessibilityIdentifier("trash.list")
      .safeAreaInset(edge: .bottom) {
        if path.isEmpty { TrashCloseButton(action: close) }
      }
      .navigationTitle("Deleted files")
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
            .disabled(!available || controller.phase == .loading)
            .accessibilityIdentifier("trash.refresh")
        }
      }
      .navigationDestination(for: Data.self) { identity in
        TrashDetailsView(context: context, identity: identity, controller: controller, close: close)
      }
    }
    .task(id: scenePhase) {
      #if DEBUG
        initialTaskObserved?(scenePhase)
      #endif
      guard store.trashContextIsCurrent(context) else {
        invalidate()
        dismiss()
        return
      }
      // Initial inactive rendering must not consume the one idle load opportunity.
      if available && controller.phase == .idle && openingFailure == nil { refresh() }
    }
    .onChange(of: controller.phase) { _, phase in
      if phase == .unavailable || phase == .loading { path.removeAll() }
    }
    .onChange(of: store.trashContextIsCurrent(context)) { _, current in
      if !current { invalidate() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active {
        invalidate()
        dismiss()
      }
    }
    .onDisappear { invalidate() }
  }

  private func refresh() {
    guard available, controller.phase != .loading else { return }
    path.removeAll()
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
    controller.invalidate()
    openingFailure = nil
    path.removeAll()
  }

  private func close() {
    invalidate()
    dismiss()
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

private struct TrashScopeSection: View {
  let context: TrashContext
  let checkedSpace: CloudSpace?

  var body: some View {
    Section {
      Text(verbatim: context.session.account.displayName).font(.headline)
        .fixedSize(horizontal: false, vertical: true)
      Text(verbatim: "Server: \(context.session.account.server.host ?? "")")
        .font(.caption).foregroundStyle(RaiunTheme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
      Text(verbatim: "Space: \(checkedSpace?.name ?? context.space.name)")
        .font(.body).fixedSize(horizontal: false, vertical: true)
    }
  }
}

private struct TrashDetailsView: View {
  let context: TrashContext
  let identity: Data
  @ObservedObject var controller: TrashController
  let close: () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase

  private var entry: TrashEntry? {
    guard scenePhase == .active, controller.phase == .loaded,
      store.trashContextIsCurrent(context)
    else { return nil }
    return controller.listing?.entries.first { Data($0.id.utf8) == identity }
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        if let entry {
          value("Account", context.session.account.displayName)
          value(
            "Server", context.session.account.server.host ?? "",
            spokenLabel: "Server: \(context.session.account.server.host ?? "")")
          value("Space", controller.listing?.space.name ?? context.space.name)
          value("Name", entry.name)
          value("Kind", entry.isFolder ? "Folder" : "File")
          value("Original location", entry.originalPath ?? "Original location unknown")
          value(
            "Size",
            entry.size.map {
              $0 == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
            } ?? "Size unknown")
          VStack(alignment: .leading, spacing: 4) {
            Text("Deleted").font(.caption).foregroundStyle(RaiunTheme.mutedText)
            if let date = entry.deletedAt {
              Text(date, format: .dateTime.year().month().day().hour().minute())
            } else {
              Text("Deletion time unknown")
            }
          }
          value("Encryption", TrashMetadata.encryption(entry))
          Text(
            "These are server-reported details. The original location is not a restore destination."
          )
          .font(.caption).foregroundStyle(RaiunTheme.mutedText)
        } else {
          Text(AccountTrashError.unavailable.localizedDescription)
            .accessibilityIdentifier("trash.detail-unavailable")
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading).padding()
    }
    .accessibilityIdentifier("trash.details")
    .safeAreaInset(edge: .bottom) { TrashCloseButton(action: close) }
    .navigationTitle("Deleted item")
  }

  private func value(_ title: String, _ value: String, spokenLabel: String? = nil) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(verbatim: title).font(.caption).foregroundStyle(RaiunTheme.mutedText)
      Text(verbatim: value).font(.body).fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(Text(verbatim: spokenLabel ?? value))
    }
  }
}

private enum TrashMetadata {
  static func encryption(_ entry: TrashEntry) -> String {
    entry.encryption == .encrypted ? "Encrypted item" : "Encryption status unknown"
  }
}
