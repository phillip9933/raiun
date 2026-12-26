import Foundation
import RaiunCore
import SwiftUI
import UIKit

/// Account Shares content for an existing navigation stack. Snapshots and the
/// selected category are volatile and belong only to the current admitted scene.
struct AccountSharesRoot: View {
  let context: AccountSearchContext
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore

  var body: some View {
    AccountSharesContent(context: context, access: store.appLock, onLocated: onLocated)
  }
}

private enum AccountSharesCategory: String, CaseIterable, Hashable {
  case received, outgoing, links

  var title: LocalizedStringKey {
    switch self {
    case .received: "Shared with me"
    case .outgoing: "Shared by me"
    case .links: "Public links"
    }
  }
}

private struct AccountSharesScope: Hashable {
  let contextID: UUID
  let generation: UUID
  let epoch: UUID
  let scene: AppLockSceneState.ID
  let revision: UUID
}

private struct AccountSharesContent: View {
  @Environment(\.raiunTheme) private var theme
  let context: AccountSearchContext
  @ObservedObject var access: AppLockController
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.dynamicTypeSize) private var textSize
  @State private var selected: AccountSharesCategory = .received
  @State private var selectedScope: AccountSharesScope?

  private var scope: AccountSharesScope? {
    guard scenePhase == .active, access.contentIsReady, let sceneID,
      store.receivedSharesAreCurrent(context, in: sceneID),
      let revision = access.ownerSceneRevision(sceneID)
    else { return nil }
    return AccountSharesScope(
      contextID: context.id, generation: context.generation, epoch: access.presentationIdentity,
      scene: sceneID, revision: revision)
  }

  private var category: AccountSharesCategory { selectedScope == scope ? selected : .received }

  var body: some View {
    VStack(spacing: 0) {
      if textSize.isAccessibilitySize {
        VStack(alignment: .leading, spacing: 0) { options }
          .padding(.horizontal)
      } else {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 12) { options }.fixedSize(horizontal: true, vertical: false)
          VStack(alignment: .leading, spacing: 0) { options }
        }
        .padding(.horizontal)
      }
      if let scope {
        switch category {
        case .received:
          ReceivedSharesView(context: context, showsClose: false)
        case .outgoing, .links:
          AccountShareInventoryList(
            context: context, scope: scope, category: category, access: access, onLocated: onLocated
          )
          .id(category)
        }
      } else {
        ContentUnavailableView("Shares", systemImage: "person.2")
      }
    }
    .background {
      if scope != nil {
        RaiunWallpaperCanvas()
      } else {
        theme.canvas
      }
    }
    .navigationTitle("Shares")
    .onChange(of: scope) { _, current in
      if selectedScope != current {
        selected = .received
        selectedScope = nil
      }
    }
    .onDisappear {
      selected = .received
      selectedScope = nil
    }
  }

  private var options: some View {
    ForEach(AccountSharesCategory.allCases, id: \.self) { choice in
      Button {
        guard let scope else { return }
        selectedScope = scope
        selected = choice
      } label: {
        HStack(spacing: 4) {
          if category == choice {
            Image(systemName: "checkmark").accessibilityHidden(true)
          }
          Text(choice.title).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout.weight(category == choice ? .semibold : .regular))
        .frame(minHeight: 44)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .foregroundStyle(category == choice ? theme.accent : theme.mutedText)
      .accessibilityAddTraits(category == choice ? .isSelected : [])
      .accessibilityIdentifier("shares.category.\(choice.rawValue)")
      .disabled(scope == nil)
    }
  }
}

private struct AccountShareInventoryList: View {
  @Environment(\.raiunTheme) private var theme
  let context: AccountSearchContext
  let scope: AccountSharesScope
  let category: AccountSharesCategory
  @ObservedObject var access: AppLockController
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @State private var attempt: UUID? = UUID()
  @State private var status: Status = .loading
  @State private var nameSearch: ShareNameSearchRequest?
  @State private var details: DetailsRequest?
  @AppStorage(BrowserFileLayout.storageKey) private var layout = BrowserFileLayout.list

  private enum Status {
    case idle, loading, failed, unsupported
    case loaded(AccountShareInventory)
  }

  private struct Request: Equatable {
    let attempt: UUID?
    let current: Bool
  }

  private struct DetailsRequest: Identifiable {
    let id = UUID()
    let attempt: UUID
    let snapshot: AccountShareInventory
    let row: AccountShareInventoryRow
  }

  private var current: Bool {
    scenePhase == .active && access.contentIsReady && access.presentationIdentity == scope.epoch
      && access.ownerSceneRevision(scope.scene) == scope.revision
      && store.receivedSharesAreCurrent(context, in: scope.scene)
  }

  var body: some View {
    let request = Request(attempt: attempt, current: current)
    List {
      if current {
        if UIDevice.current.userInterfaceIdiom != .phone {
          Section {
            Text(verbatim: context.account.displayName).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.account.server.host ?? "")
              .font(.caption).foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        inventory
      }
    }
    .listStyle(.insetGrouped)
    .privacySensitive()
    .scrollContentBackground(.hidden)
    .accessibilityIdentifier("shares.inventory.\(category.rawValue)")
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
        Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
          .disabled(!current || isLoading)
          .accessibilityIdentifier("shares.inventory.refresh")
        ReceivedShareLayoutControl(
          layout: $layout, enabled: current, identifier: "shares.inventory.layout")
      }
    }
    .sheet(item: $nameSearch) { search in
      SearchView(
        context: context, initialPattern: search.pattern,
        notice: "Results may include other items with the same name.",
        isPresentationCurrent: { searchIsCurrent(search) },
        canReturnAfterLocating: { returnIsCurrent },
        onLocated: onLocated)
    }
    .sheet(item: $details) { detail in
      AccountShareDetailsView(
        kind: kindLabel(detail.row.kind),
        isCurrent: { detailsAreCurrent(detail) },
        load: {
          try await store.accountShareInventoryDetails(
            for: detail.row, in: detail.snapshot, context: context, scene: scope.scene,
            sceneRevision: scope.revision)
        },
        revoke: { review in
          guard detailsAreCurrent(detail) else { throw CancellationError() }
          if review.canRevokePublicLink {
            return try await store.revokePublicInventoryLink(
              review, in: detail.snapshot, context: context, scene: scope.scene,
              sceneRevision: scope.revision)
          }
          return try await store.revokeAccountInventoryShare(
            review, context: context, scene: scope.scene, sceneRevision: scope.revision)
        },
        locate: { review in
          guard detailsAreCurrent(detail) else { throw CancellationError() }
          let location: SearchLocation
          if review.canLocatePublicLinkResource {
            location = try await store.locatePublicInventoryResource(
              review, in: detail.snapshot, context: context, scene: scope.scene,
              sceneRevision: scope.revision)
          } else {
            location = try await store.locateAccountInventoryResource(
              review, in: detail.snapshot, context: context, scene: scope.scene,
              sceneRevision: scope.revision)
          }
          try Task.checkCancellation()
          guard detailsAreCurrent(detail) else { throw CancellationError() }
          try store.installSearchLocation(location, context: context)
          details = nil
          onLocated()
        },
        copyLink: { review in
          guard detailsAreCurrent(detail) else { throw CancellationError() }
          let link = try await store.retrievePublicInventoryLink(
            review, in: detail.snapshot, context: context, scene: scope.scene,
            sceneRevision: scope.revision)
          try Task.checkCancellation()
          guard detailsAreCurrent(detail), UIApplication.shared.applicationState == .active,
            UIApplication.shared.isProtectedDataAvailable
          else { throw CancellationError() }
          copyPublicLinkOnThisDevice(link)
        },
        onRevoked: { refreshed in
          guard detailsAreCurrent(detail) else { return }
          status = .loaded(refreshed)
          details = nil
        })
    }
    .task(id: request) { await load(request) }
    .onChange(of: current) { _, valid in
      if !valid {
        nameSearch = nil
        details = nil
        attempt = nil
        status = .idle
      }
    }
    .onDisappear {
      nameSearch = nil
      details = nil
      attempt = nil
      status = .idle
    }
  }

  private var isLoading: Bool {
    if case .loading = status { return true }
    return false
  }

  @ViewBuilder private var inventory: some View {
    switch status {
    case .idle:
      Button("Check shares") { refresh() }.disabled(!current)
    case .loading:
      ProgressView("Checking sharing…")
      Button("Cancel check", role: .cancel) {
        attempt = nil
        status = .idle
      }
      .accessibilityIdentifier("shares.inventory.cancel")
    case .failed:
      Text("Shared items could not be loaded.").fixedSize(horizontal: false, vertical: true)
      Button("Try again") { refresh() }.disabled(!current)
    case .unsupported:
      Text("This server does not advertise sharing support.")
        .fixedSize(horizontal: false, vertical: true)
    case .loaded(let snapshot):
      let rows = snapshot.rows.filter { row in
        category == .links ? row.kind == .publicLink : row.kind != .publicLink
      }
      if rows.isEmpty {
        Text("The server returned no shares in this category.")
          .fixedSize(horizontal: false, vertical: true)
      }
      ReceivedShareItems(
        items: rows, layout: layout, gridIdentifier: "shares.inventory.grid"
      ) { row in
        inventoryRow(row)
      }
    }
  }

  private func inventoryRow(_ row: AccountShareInventoryRow) -> some View {
    VStack(alignment: .leading, spacing: layout == .condensed ? 2 : 6) {
      Text(verbatim: row.path ?? String(localized: "Name unavailable"))
        .font(.body).fixedSize(horizontal: false, vertical: true)
      Text(kindLabel(row.kind))
        .font(.caption).foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
      if let name = row.recipientName {
        LabeledContent("Recipient") { Text(verbatim: name) }
      }
      if let label = row.label {
        LabeledContent("Label") { Text(verbatim: label) }
      }
      if let expiration = row.expiration {
        LabeledContent("Expiration") { Text(verbatim: expiration) }
      }
      if row.canOpenDetails {
        Button("Share details") { openDetails(row) }
          .buttonStyle(.borderless)
          .frame(minHeight: 44)
          .disabled(!current)
          .accessibilityIdentifier("shares.inventory.details.\(row.id.uuidString)")
      }
      if ShareNameSearchRequest.pattern(from: row.path) != nil {
        Button("Search for this name") { searchForName(row) }
          .buttonStyle(.borderless)
          .frame(minHeight: 44)
          .disabled(!current)
          .accessibilityIdentifier("shares.inventory.search-name.\(row.id.uuidString)")
      }
    }
    .accessibilityElement(children: .contain)
  }

  private var returnIsCurrent: Bool {
    scenePhase == .active && store.contentIsReady && access.contentIsReady
      && access.presentationIdentity == scope.epoch
      && access.ownerSceneRevision(scope.scene) == scope.revision
      && !store.recoveryRequired && !store.recoveryInProgress
      && store.selectedAccount == context.account && store.accounts.contains(context.account)
      && store.selectedAccount?.id.utf8.elementsEqual(context.account.id.utf8) == true
      && store.selectedAccount?.server.absoluteString.utf8.elementsEqual(
        context.account.server.absoluteString.utf8) == true
  }

  private func searchIsCurrent(_ search: ShareNameSearchRequest) -> Bool {
    guard current, nameSearch?.id == search.id, attempt == search.inventoryAttempt,
      case .loaded(let snapshot) = status,
      let row = snapshot.rows.first(where: { $0.id == search.rowID })
    else { return false }
    return search.matches(rowID: row.id, inventoryAttempt: search.inventoryAttempt, path: row.path)
      && (category == .links ? row.kind == .publicLink : row.kind != .publicLink)
  }

  private func searchForName(_ row: AccountShareInventoryRow) {
    guard current, nameSearch == nil, details == nil, let attempt,
      case .loaded(let snapshot) = status,
      snapshot.rows.contains(where: { $0.id == row.id }),
      category == .links ? row.kind == .publicLink : row.kind != .publicLink,
      let request = ShareNameSearchRequest(rowID: row.id, inventoryAttempt: attempt, path: row.path)
    else { return }
    nameSearch = request
  }

  private func openDetails(_ row: AccountShareInventoryRow) {
    guard current, nameSearch == nil, details == nil, row.canOpenDetails, let attempt,
      case .loaded(let snapshot) = status,
      snapshot.rows.contains(where: { $0.id == row.id }),
      category == .links ? row.kind == .publicLink : row.kind != .publicLink
    else { return }
    details = DetailsRequest(attempt: attempt, snapshot: snapshot, row: row)
  }

  private func detailsAreCurrent(_ detail: DetailsRequest) -> Bool {
    current && details?.id == detail.id && attempt == detail.attempt
  }

  private func kindLabel(_ kind: ItemShareKind) -> LocalizedStringKey {
    switch kind {
    case .user: "User share"
    case .group: "Group share"
    case .publicLink: "Public link"
    case .unsupported: "Unsupported share type"
    }
  }

  private func refresh() {
    guard current else { return }
    nameSearch = nil
    details = nil
    status = .loading
    attempt = UUID()
  }

  private func load(_ request: Request) async {
    guard request.current, let id = request.attempt, current, attempt == id else { return }
    status = .loading
    do {
      let snapshot = try await store.accountShareInventory(
        context, in: scope.scene, sceneRevision: scope.revision)
      guard !Task.isCancelled, current, attempt == id else { return }
      status = .loaded(snapshot)
    } catch {
      guard !Task.isCancelled, current, attempt == id else { return }
      status = (error as? ItemSharingError) == .unsupported ? .unsupported : .failed
    }
  }
}
