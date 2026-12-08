import Combine
import Foundation
import RaiunCore

@MainActor
final class SpaceMembersController: @preconcurrency ObservableObject {
  enum Phase: Equatable { case idle, loading, loaded, changingRole, cancelled, failed, unavailable }

  private enum Operation: Equatable {
    case list, changeRole

    var phase: Phase {
      switch self {
      case .list: .loading
      case .changeRole: .changingRole
      }
    }
  }
  let objectWillChange = ObservableObjectPublisher()
  private(set) var phase: Phase = .idle
  private(set) var listing: SpaceMembersListing?
  private(set) var failure: String?
  private(set) var sceneIsActive = false
  private(set) var roleChanged = false
  private var roleChangesSupported = false

  private var epoch = UUID()
  private var task: Task<Void, Never>?
  private var observation: AnyCancellable?

  var isWorking: Bool { phase == .loading || phase == .changingRole }

  func enterActiveScene() {
    guard phase != .unavailable else { return }
    sceneIsActive = true
  }

  @discardableResult
  func load(
    context: SpaceMembersContext, using services: SpaceMembersServices
  ) -> Task<Void, Never>? {
    run(context: context, using: services, operation: .list, perform: services.list)
  }

  func roleChoices(for member: SpaceMember) -> [SpaceMemberRole] {
    guard let listing = roleListing(for: member), let roles = listing.allowedRoles else {
      return []
    }
    let rolesByName = Dictionary(grouping: roles, by: \.name)
    return roles.filter { role in
      rolesByName[role.name]?.count == 1
        && (try? listing.prepareRoleChange(permissionID: member.id, roleID: role.id)) != nil
    }
  }

  func prepareRoleChange(member: SpaceMember, role: SpaceMemberRole) -> SpaceMemberRoleChange? {
    guard let listing = roleListing(for: member),
      listing.allowedRoles?.filter({ $0.name == role.name }).count == 1
    else { return nil }
    return try? listing.prepareRoleChange(permissionID: member.id, roleID: role.id)
  }

  private func roleListing(for member: SpaceMember) -> SpaceMembersListing? {
    guard sceneIsActive, phase == .loaded, roleChangesSupported, let listing,
      !member.name.utf8.elementsEqual(member.identityID.utf8)
    else { return nil }
    // Keep opaque IDs private. A displayed name must identify one row before editing.
    guard
      !listing.members.contains(where: {
        SpaceMemberLabels.name($0) == member.name && $0.key != member.key
      })
    else { return nil }
    return listing
  }

  @discardableResult
  func changeRole(
    _ confirmed: SpaceMemberRoleChange, context: SpaceMembersContext,
    using services: SpaceMembersServices
  ) -> Task<Void, Never>? {
    guard phase == .loaded else { return nil }
    guard let change = services.changeRole,
      let fresh = prepareRoleChange(member: confirmed.member, role: confirmed.role),
      fresh.member.identityID.utf8.elementsEqual(confirmed.member.identityID.utf8),
      fresh.member.name.utf8.elementsEqual(confirmed.member.name.utf8),
      fresh.member.kind == confirmed.member.kind,
      fresh.member.roles.elementsEqual(
        confirmed.member.roles,
        by: {
          $0.utf8.elementsEqual($1.utf8)
        }),
      fresh.role.name.utf8.elementsEqual(confirmed.role.name.utf8)
    else {
      roleChangeOpeningFailed(SpaceMemberRoleChangeError.changed)
      return nil
    }
    return run(context: context, using: services, operation: .changeRole) {
      try await change(confirmed)
    }
  }

  func roleChangeOpeningFailed(_ error: Error) {
    guard sceneIsActive, phase == .loaded else { return }
    publish(.failed, failure: Self.roleChangeMessage(error))
  }

  private func run(
    context: SpaceMembersContext, using services: SpaceMembersServices, operation: Operation,
    perform: @escaping @MainActor () async throws -> SpaceMembersListing
  ) -> Task<Void, Never>? {
    guard !isWorking, phase != .unavailable else { return nil }
    guard sceneIsActive, services.current(), !Task.isCancelled else {
      invalidate()
      return nil
    }
    observation?.cancel()
    observation = services.invalidations.sink { [weak self] _ in self?.invalidate() }
    let ticket = UUID()
    epoch = ticket
    publish(operation.phase)
    // A synchronous observer can close the sheet when the operation starts.
    guard epoch == ticket else { return nil }
    guard sceneIsActive, services.current() else {
      invalidate()
      return nil
    }
    let work = Task { [weak self] in
      do {
        try Task.checkCancellation()
        guard let self, self.epoch == ticket else { return }
        guard self.sceneIsActive, services.current() else {
          self.invalidate()
          return
        }
        let rows = try await perform()
        try Task.checkCancellation()
        guard self.epoch == ticket, self.sceneIsActive else { return }
        guard services.current() else {
          self.invalidate()
          return
        }
        guard context.accepts(rows) else {
          self.invalidate()
          return
        }
        self.publish(
          .loaded, listing: rows, roleChangesSupported: services.changeRole != nil,
          roleChanged: operation == .changeRole)
      } catch {
        guard let self, self.epoch == ticket, self.sceneIsActive else { return }
        guard services.current() else {
          self.invalidate()
          return
        }
        if operation == .changeRole {
          self.publish(.failed, failure: Self.roleChangeMessage(error))
        } else if error is CancellationError || Task.isCancelled {
          self.publish(.cancelled)
        } else {
          self.publish(.failed, failure: Self.message(error))
        }
      }
      guard let self, self.epoch == ticket else { return }
      self.task = nil
    }
    task = work
    return work
  }

  func openingFailed(_ error: Error) {
    guard sceneIsActive, phase != .unavailable else { return }
    publish(.failed, failure: Self.message(error))
  }

  func cancel() {
    guard phase != .unavailable, phase != .changingRole else { return }
    clear(.cancelled)
  }

  func invalidate() {
    sceneIsActive = false
    clear(.unavailable)
  }

  private func clear(_ phase: Phase) {
    epoch = UUID()
    task?.cancel()
    task = nil
    observation?.cancel()
    observation = nil
    publish(phase)
  }

  private func publish(
    _ phase: Phase, listing: SpaceMembersListing? = nil, failure: String? = nil,
    roleChangesSupported: Bool = false, roleChanged: Bool = false
  ) {
    self.phase = phase
    self.listing = listing
    self.failure = failure
    self.roleChangesSupported = roleChangesSupported
    self.roleChanged = roleChanged
    // Notify after the full state change so reentrant invalidation cannot restore old records.
    objectWillChange.send()
  }

  private static func roleChangeMessage(_ error: Error) -> String {
    if error as? SpaceMemberRoleChangeError == .changed {
      return String(
        localized: "The member or available roles changed. Refresh before trying again.")
    }
    if error as? SpaceMemberRoleChangeError == .unavailable {
      return String(localized: "The role could not be changed. Refresh before trying again.")
    }
    return String(
      localized: "The role change could not be confirmed. Refresh to check the current role.")
  }

  private static func message(_ error: Error) -> String {
    if let account = error as? SpaceMembersError { return account.localizedDescription }
    if let cloud = error as? CloudError { return cloud.localizedDescription }
    if error is LocalStorageError { return "Unlock your device to access this account." }
    return "Space members could not be checked. Check your connection and account, then refresh."
  }
}

/// The parser's ID fallback remains useful to non-UI callers; this screen never prints opaque IDs.
enum SpaceMemberLabels {
  static func name(_ member: SpaceMember) -> String {
    if member.name.utf8.elementsEqual(member.identityID.utf8) {
      return member.kind == .group ? "Unnamed group" : "Unnamed member"
    }
    return member.name
  }

  static func roles(_ member: SpaceMember, in listing: SpaceMembersListing) -> [String] {
    var seen = Set<Data>()
    return member.roles.compactMap { id in
      let name =
        listing.allowedRoles?.first(where: { $0.id.utf8.elementsEqual(id.utf8) })?.name
        ?? "Role name unavailable"
      return seen.insert(Data(name.utf8)).inserted ? name : nil
    }
  }
}
