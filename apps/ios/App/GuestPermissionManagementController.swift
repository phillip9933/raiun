import Combine
import Foundation
import RaiunCore

@MainActor
final class GuestPermissionManagementController: ObservableObject {
  static let maximumReceipts = 16
  private enum Outcome {
    case running, acknowledged, uncertain
    case notDispatched(String)
  }
  private struct Pending {
    let desired: GuestPermissionDesiredState
    var outcome: Outcome
  }
  private struct Presentation {
    let source: GuestPermissionsContext
    let current: @MainActor () -> Bool
    var id: UUID { source.sharing.id }
    var target: GuestInvitationTarget { GuestInvitationTarget(source) }
  }
  @Published private var revision = UUID()
  private var presentation: Presentation?
  private var observation: AnyCancellable?
  private var verified: GuestInventoryObservation?
  private var selected: GuestPermissionManagementContext?
  private var receipts: [GuestInvitationTarget: Pending] = [:]
  private var task: Task<Void, Never>?
  private var owner: UUID?
  private var running: UUID?
  private var cancelled = false
  private var lastNotice: String?
  private(set) var inventoryBoundary = UUID()
  var busy: Bool { task != nil }

  func present(using services: GuestPermissionsServices) {
    let id = services.context.sharing.id
    guard services.current() else {
      close(id: id)
      return
    }
    guard presentation?.id != id else { return }
    if busy {
      cancelled = true
      task?.cancel()
    }
    presentation = Presentation(source: services.context, current: services.current)
    verified = nil
    selected = nil
    lastNotice = nil
    observation?.cancel()
    observation = services.invalidations.sink { [weak self] _ in self?.close(id: id) }
    revision = UUID()
  }
  func close(id: UUID) {
    var changed = false
    if presentation?.id == id {
      presentation = nil
      verified = nil
      selected = nil
      lastNotice = nil
      observation?.cancel()
      observation = nil
      changed = true
    }
    if owner == id && busy && !cancelled {
      cancelled = true
      task?.cancel()
      changed = true
    }
    if changed { revision = UUID() }
  }
  func discardChoices(id: UUID) {
    guard presentation?.id == id else { return }
    verified = nil
    selected = nil
    lastNotice = nil
    revision = UUID()
  }
  func needsRefresh(id: UUID) -> Bool {
    guard let presentation, presentation.id == id else { return true }
    return receipts[presentation.target] != nil
  }
  func observed(_ read: GuestInventoryObservation, id: UUID, boundary: UUID) {
    guard !busy, boundary == inventoryBoundary, let presentation, presentation.id == id,
      presentation.current(), presentation.source.accepts(read.listing)
    else { return }
    if let pending = receipts[presentation.target] {
      switch pending.outcome {
      case .notDispatched: receipts[presentation.target] = nil
      case .acknowledged, .uncertain:
        guard pending.desired.matches(read.listing) else {
          verified = nil
          selected = nil
          lastNotice =
            "The requested guest state is not confirmed in this inventory. No repeat request was sent."
          revision = UUID()
          return
        }
        receipts[presentation.target] = nil
        lastNotice =
          "The requested guest state matches the latest inventory. Effective access can still depend on other grants."
      case .running: return
      }
    }
    verified = read
    selected = nil
    revision = UUID()
  }
  func canChoose(_ guest: GuestPermission, id: UUID, readID: UUID?) -> Bool {
    guard !busy, let presentation, presentation.id == id, presentation.current(),
      receipts[presentation.target] == nil, receipts.count < Self.maximumReceipts,
      let verified, verified.id == readID,
      verified.listing.guests.contains(where: { GuestPermissionsContext.sameGuest($0, guest) })
    else { return false }
    return true
  }
  func open(_ guest: GuestPermission, id: UUID, readID: UUID?, revoking: Bool)
    -> GuestPermissionManagementContext?
  {
    guard selected == nil, canChoose(guest, id: id, readID: readID), let presentation, let verified
    else { return nil }
    let context = GuestPermissionManagementContext(
      source: presentation.source, readID: verified.id,
      boundary: inventoryBoundary, expected: guest, roles: verified.listing.roles,
      revoking: revoking)
    selected = context
    revision = UUID()
    return context
  }
  func formIsCurrent(_ context: GuestPermissionManagementContext) -> Bool {
    selected?.id == context.id && context.boundary == inventoryBoundary
      && canChoose(context.expected, id: context.source.sharing.id, readID: context.readID)
  }
  func dismissForm(_ context: GuestPermissionManagementContext) {
    guard selected?.id == context.id else { return }
    selected = nil
    revision = UUID()
  }
  func hasForm(id: UUID) -> Bool { selected?.source.sharing.id == id }
  func selectedContext(id: UUID, revoking: Bool) -> GuestPermissionManagementContext? {
    guard let selected, selected.source.sharing.id == id, selected.revoking == revoking,
      formIsCurrent(selected)
    else { return nil }
    return selected
  }
  @discardableResult
  func send(
    _ context: GuestPermissionManagementContext, draft: GuestPermissionUpdateDraft?,
    using services: GuestPermissionMutationServices
  ) -> Task<Void, Never>? {
    guard context.revoking == (draft == nil),
      services.context.sharing.id == context.source.sharing.id,
      GuestPermissionsContext.sameURL(services.context.folder, context.source.folder),
      formIsCurrent(context), services.current(), services.canBegin(), !Task.isCancelled
    else { return nil }
    if let draft {
      guard context.roles.contains(where: { $0.id.utf8.elementsEqual(draft.roleID.utf8) }),
        (try? draft.validate()) != nil
      else { return nil }
    }
    guard formIsCurrent(context), services.current(), !Task.isCancelled else { return nil }
    let ticket = UUID()
    let target = GuestInvitationTarget(context.source)
    receipts[target] = Pending(
      desired: GuestPermissionDesiredState(expected: context.expected, draft: draft),
      outcome: .running)
    selected = nil
    verified = nil
    lastNotice = nil
    owner = context.source.sharing.id
    running = ticket
    cancelled = false
    let work = Task { [weak self] in
      guard let self else { return }
      defer { self.finish(ticket) }
      do {
        try Task.checkCancellation()
        guard services.current(), services.canBegin() else { throw CancellationError() }
        try Task.checkCancellation()
        let receipt = try await services.mutate(context.expected, draft)
        guard context.source.accepts(receipt, expected: context.expected, draft: draft) else {
          throw GuestPermissionMutationError.outcomeUncertain
        }
        let current = services.current()
        self.receipts[target]?.outcome =
          Task.isCancelled || !current || self.presentation?.id != context.source.sharing.id
          ? .uncertain : .acknowledged
      } catch {
        self.receipts[target]?.outcome =
          (error as? GuestPermissionMutationError) == .outcomeUncertain
          ? .uncertain : .notDispatched(Self.message(error))
      }
    }
    task = work
    revision = UUID()
    return work
  }
  func cancel() {
    guard busy, !cancelled else { return }
    cancelled = true
    task?.cancel()
    selected = nil
    verified = nil
    revision = UUID()
  }
  func canCancel(id: UUID) -> Bool { busy && owner == id && !cancelled }
  func drain() async { await task?.value }
  func notice(id: UUID) -> String? {
    guard let presentation, presentation.id == id, presentation.current() else { return nil }
    if busy {
      if owner != id { return "A previous guest change is finishing." }
      return cancelled
        ? "Cancellation requested. Waiting for the guest change to finish…"
        : "Changing the selected guest invitation…"
    }
    if let lastNotice { return lastNotice }
    guard let pending = receipts[presentation.target] else {
      return receipts.count >= Self.maximumReceipts
        ? "The guest reconciliation limit is full. Refresh earlier items before another change."
        : nil
    }
    switch pending.outcome {
    case .acknowledged:
      return
        "The server acknowledged the guest change. Refresh guest invitations to confirm its record."
    case .uncertain:
      return "The guest change may have completed. Refresh and reconcile before another change."
    case .notDispatched(let message):
      return message + " Refresh guest invitations before another change."
    case .running: return "Waiting for the guest change to finish…"
    }
  }
  private func finish(_ ticket: UUID) {
    guard running == ticket else { return }
    inventoryBoundary = UUID()
    task = nil
    owner = nil
    running = nil
    cancelled = false
    revision = UUID()
  }
  private static func message(_ error: Error) -> String {
    if error is CancellationError { return "The guest change was cancelled before dispatch." }
    if let error = error as? GuestPermissionMutationError { return error.localizedDescription }
    if let error = error as? AccountGuestPermissionsError { return error.localizedDescription }
    if let error = error as? CloudError { return error.localizedDescription }
    return "The guest change could not start. Check the account and connection."
  }
}
