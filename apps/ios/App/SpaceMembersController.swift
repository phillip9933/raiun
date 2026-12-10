import Combine
import Foundation
import RaiunCore

@MainActor
final class SpaceMembersController: @preconcurrency ObservableObject {
  enum Phase: Equatable {
    case idle, loading, loaded, changingRole, inviting, removing, cancelled, failed, unavailable
  }

  private enum Operation: Equatable {
    case list, changeRole, invite, remove

    var phase: Phase {
      switch self {
      case .list: .loading
      case .changeRole: .changingRole
      case .invite: .inviting
      case .remove: .removing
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
  private var invitationsSupported = false
  private var removalsSupported = false
  private(set) var memberRemoved = false
  private(set) var invitationSent = false
  private(set) var draft: InvitationDraft?
  private var directoryTask: Task<Void, Never>?
  private var directoryTicket = UUID()

  struct InvitationDraft {
    var id = UUID()
    var query = ""
    var kind: SpaceMember.Kind = .user
    var searching = false
    var results: [SpaceMemberInviteRecipient]?
    var recipient: SpaceMemberInviteRecipient?
    var role: SpaceMemberRole?
    var review: InvitationReview?
    var message: String?
  }

  struct InvitationReview {
    let id = UUID()
    let plan: SpaceMemberInvitation
  }

  private var epoch = UUID()
  private var task: Task<Void, Never>?
  private var observation: AnyCancellable?

  var isMutating: Bool { phase == .changingRole || phase == .inviting || phase == .removing }
  var isWorking: Bool { phase == .loading || isMutating }

  var canOpenInvitation: Bool {
    sceneIsActive && phase == .loaded && invitationsSupported && listing?.canInviteMember == true
      && !invitationRoles.isEmpty
  }

  var invitationRoles: [SpaceMemberRole] { listing?.invitationRoles ?? [] }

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
    guard roleChangesSupported, let listing = mutationListing(for: member),
      let roles = listing.allowedRoles
    else {
      return []
    }
    let rolesByName = Dictionary(grouping: roles, by: \.name)
    return roles.filter { role in
      rolesByName[role.name]?.count == 1
        && (try? listing.prepareRoleChange(permissionID: member.id, roleID: role.id)) != nil
    }
  }

  func prepareRoleChange(member: SpaceMember, role: SpaceMemberRole) -> SpaceMemberRoleChange? {
    guard roleChangesSupported, let listing = mutationListing(for: member),
      listing.allowedRoles?.filter({ $0.name == role.name }).count == 1
    else { return nil }
    return try? listing.prepareRoleChange(permissionID: member.id, roleID: role.id)
  }

  private func mutationListing(for member: SpaceMember) -> SpaceMembersListing? {
    guard sceneIsActive, phase == .loaded, draft == nil, let listing,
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
      Self.matchesReviewedMember(fresh.member, confirmed.member),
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

  func prepareRemoval(member: SpaceMember) -> SpaceMemberRemoval? {
    guard removalsSupported, let listing = mutationListing(for: member) else { return nil }
    return try? listing.prepareRemoval(permissionID: member.id)
  }

  @discardableResult
  func removeMember(
    _ confirmed: SpaceMemberRemoval, context: SpaceMembersContext,
    using services: SpaceMembersServices
  ) -> Task<Void, Never>? {
    guard phase == .loaded else { return nil }
    guard let removal = services.removeMember,
      SpaceMembersContext.sameSpace(confirmed.space, context.space),
      let fresh = prepareRemoval(member: confirmed.member),
      SpaceMembersContext.sameSpace(fresh.space, confirmed.space),
      Self.matchesReviewedMember(fresh.member, confirmed.member),
      fresh.role.name.utf8.elementsEqual(confirmed.role.name.utf8)
    else {
      removalOpeningFailed(SpaceMemberRemovalError.changed)
      return nil
    }
    return run(context: context, using: services, operation: .remove) {
      try await removal(confirmed)
    }
  }

  func removalOpeningFailed(_ error: Error) {
    guard sceneIsActive, phase == .loaded else { return }
    publish(.failed, failure: Self.removalMessage(error))
  }

  private static func matchesReviewedMember(_ current: SpaceMember, _ reviewed: SpaceMember)
    -> Bool
  {
    current.key == reviewed.key && current.kind == reviewed.kind
      && current.identityID.utf8.elementsEqual(reviewed.identityID.utf8)
      && current.name.utf8.elementsEqual(reviewed.name.utf8)
      && current.roles.elementsEqual(reviewed.roles, by: { $0.utf8.elementsEqual($1.utf8) })
  }

  @discardableResult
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
          roleChanged: operation == .changeRole,
          invitationsSupported: services.invitation != nil, invitationSent: operation == .invite,
          removalsSupported: services.removeMember != nil, memberRemoved: operation == .remove)
      } catch {
        guard let self, self.epoch == ticket, self.sceneIsActive else { return }
        guard services.current() else {
          self.invalidate()
          return
        }
        if operation == .changeRole {
          self.publish(.failed, failure: Self.roleChangeMessage(error))
        } else if operation == .invite {
          self.publish(.failed, failure: Self.invitationMessage(error))
        } else if operation == .remove {
          self.publish(.failed, failure: Self.removalMessage(error))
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
    guard phase != .unavailable, !isMutating else { return }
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
    roleChangesSupported: Bool = false, roleChanged: Bool = false,
    invitationsSupported: Bool = false, invitationSent: Bool = false,
    removalsSupported: Bool = false, memberRemoved: Bool = false
  ) {
    self.phase = phase
    self.listing = listing
    self.failure = failure
    self.roleChangesSupported = roleChangesSupported
    self.roleChanged = roleChanged
    self.invitationsSupported = invitationsSupported
    self.invitationSent = invitationSent
    self.removalsSupported = removalsSupported
    self.memberRemoved = memberRemoved
    resetDirectorySearch()
    draft = nil
    // Notify after the full state change so reentrant invalidation cannot restore old records.
    objectWillChange.send()
  }

  func openInvitation() {
    guard canOpenInvitation, draft == nil else { return }
    draft = InvitationDraft()
    objectWillChange.send()
  }

  func editInvitation(query: String, kind: SpaceMember.Kind) {
    guard sceneIsActive, phase == .loaded, let draft, draft.review == nil else { return }
    resetDirectorySearch()
    self.draft = InvitationDraft(query: query, kind: kind)
    objectWillChange.send()
  }

  func closeInvitation() {
    guard draft != nil else { return }
    resetDirectorySearch()
    draft = nil
    objectWillChange.send()
  }

  func searchInvitation(context: SpaceMembersContext, using services: SpaceMembersServices) {
    guard canOpenInvitation, let listing, context.accepts(listing),
      let invitation = services.invitation,
      let draft, !draft.searching, draft.review == nil
    else { return }
    guard services.current() else {
      invalidate()
      return
    }
    resetDirectorySearch()
    let ticket = directoryTicket
    self.draft = InvitationDraft(query: draft.query, kind: draft.kind, searching: true)
    objectWillChange.send()
    guard directoryTicket == ticket else { return }
    guard services.current() else {
      invalidate()
      return
    }

    directoryTask = Task { [weak self] in
      do {
        try Task.checkCancellation()
        guard let self, self.directoryTicket == ticket else { return }
        guard services.current() else {
          self.invalidate()
          return
        }
        let hits = try await invitation.search(listing, draft.query, draft.kind)
        try Task.checkCancellation()
        guard self.directoryTicket == ticket else { return }
        guard services.current() else {
          self.invalidate()
          return
        }
        self.finishDirectorySearch(hits, ticket: ticket)
      } catch {
        guard let self, self.directoryTicket == ticket, !Task.isCancelled else { return }
        guard services.current() else {
          self.invalidate()
          return
        }
        self.invitationSearchFailed()
      }
    }
  }

  func invitationSearchFailed() {
    guard sceneIsActive, phase == .loaded, let draft else { return }
    resetDirectorySearch()
    self.draft = InvitationDraft(
      query: draft.query, kind: draft.kind,
      message: String(localized: "Directory search failed. Check the search and try again."))
    objectWillChange.send()
  }

  private func finishDirectorySearch(_ hits: [SpaceMemberInviteRecipient], ticket: UUID) {
    guard directoryTicket == ticket, var draft else { return }
    let matchingKind = hits.filter { $0.kind == draft.kind }
    let distinct = SpaceMemberInviteRecipient.selectable(matchingKind)
    draft.searching = false
    draft.results = distinct
    if distinct.count != hits.count {
      draft.message = String(localized: "Some results could not be identified by name.")
    }
    self.draft = draft
    directoryTask = nil
    objectWillChange.send()
  }

  func selectInvitationRecipient(_ recipient: SpaceMemberInviteRecipient, draftID: UUID) {
    guard canOpenInvitation, var draft, draft.id == draftID, draft.review == nil,
      let current = draft.results?.first(where: {
        $0.key == recipient.key && $0.name.utf8.elementsEqual(recipient.name.utf8)
      })
    else { return }
    draft.id = UUID()
    draft.recipient = current
    draft.role = nil
    self.draft = draft
    objectWillChange.send()
  }

  func selectInvitationRole(_ role: SpaceMemberRole, draftID: UUID) {
    guard canOpenInvitation, var draft, draft.id == draftID, draft.review == nil,
      draft.recipient != nil,
      let current = invitationRoles.first(where: {
        $0.key == role.key && $0.name.utf8.elementsEqual(role.name.utf8)
      })
    else { return }
    draft.id = UUID()
    draft.role = current
    self.draft = draft
    objectWillChange.send()
  }

  func reviewInvitation(draftID: UUID) {
    guard canOpenInvitation, let listing, var draft, draft.id == draftID, draft.review == nil,
      let recipient = draft.recipient, let role = draft.role
    else { return }
    do {
      let plan = try listing.prepareInvitation(recipient: recipient, roleID: role.id)
      draft.review = InvitationReview(plan: plan)
      draft.message = nil
    } catch {
      draft.message = Self.invitationMessage(error)
    }
    self.draft = draft
    objectWillChange.send()
  }

  func editInvitationReview(reviewID: UUID) {
    guard canOpenInvitation, var draft, draft.review?.id == reviewID else { return }
    draft.id = UUID()
    draft.review = nil
    self.draft = draft
    objectWillChange.send()
  }

  func sendInvitation(
    reviewID: UUID, context: SpaceMembersContext, using services: SpaceMembersServices
  ) {
    guard canOpenInvitation, let listing, context.accepts(listing),
      let review = draft?.review, review.id == reviewID, let invitation = services.invitation
    else { return }
    let confirmed = review.plan
    guard services.current() else {
      invalidate()
      return
    }
    do {
      let plan = try listing.prepareInvitation(
        recipient: confirmed.recipient, roleID: confirmed.role.id)
      guard plan.role.name.utf8.elementsEqual(confirmed.role.name.utf8) else {
        throw SpaceMemberInvitationError.changed
      }
      run(context: context, using: services, operation: .invite) {
        try await invitation.send(confirmed)
      }
    } catch {
      invitationOpeningFailed(error)
    }
  }

  func invitationOpeningFailed(_ error: Error) {
    guard sceneIsActive, phase == .loaded else { return }
    publish(.failed, failure: Self.invitationMessage(error))
  }

  private func resetDirectorySearch() {
    directoryTicket = UUID()
    directoryTask?.cancel()
    directoryTask = nil
  }

  private static func invitationMessage(_ error: Error) -> String {
    switch error as? SpaceMemberInvitationError {
    case .alreadyGranted:
      String(localized: "This recipient already has a grant in this Space.")
    case .changed, .unavailable:
      String(localized: "The invitation is no longer available. Refresh before trying again.")
    default:
      String(localized: "The invitation could not be confirmed. Refresh to check Space members.")
    }
  }

  private static func removalMessage(_ error: Error) -> String {
    switch error as? SpaceMemberRemovalError {
    case .changed, .unavailable:
      String(localized: "This grant is no longer available to remove. Refresh before trying again.")
    default:
      String(localized: "The removal could not be confirmed. Refresh to check Space members.")
    }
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
