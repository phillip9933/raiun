import Combine
import Foundation
import RaiunCore

/// AppStore owns this task across sheet dismissal. No draft or plaintext recipient is stored.
@MainActor
final class GuestInvitationCreateController: ObservableObject {
  let management = GuestPermissionManagementController()
  private enum Outcome {
    case checking, cancelled, uncertain
    case failed(String)
    case acknowledged(GuestInvitationReceiptMatch)
  }
  private struct Pending {
    let target: GuestInvitationTarget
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
  private var pending: Pending?
  private var verified: GuestInventoryObservation?
  private var formID: UUID?
  private var task: Task<Void, Never>?
  private var running: UUID?
  private var owner: UUID?
  private var settled = false
  private var cancelRequested = false
  private var lastNotice: String?
  private(set) var inventoryBoundary = UUID()

  var busy: Bool { task != nil }

  func present(using services: GuestPermissionsServices) {
    let id = services.context.sharing.id
    guard services.current() else {
      close(presentationID: id)
      return
    }
    guard presentation?.id != id else { return }
    if busy && !cancelRequested { requestCancellation() }
    presentation = Presentation(source: services.context, current: services.current)
    verified = nil
    formID = nil
    lastNotice = nil
    observation?.cancel()
    observation = services.invalidations.sink { [weak self] _ in self?.close(presentationID: id) }
    revision = UUID()
  }

  func close(presentationID: UUID) {
    var changed = false
    if presentation?.id == presentationID {
      presentation = nil
      verified = nil
      formID = nil
      lastNotice = nil
      observation?.cancel()
      observation = nil
      changed = true
    }
    if owner == presentationID && task != nil && !cancelRequested {
      requestCancellation()
      changed = true
    }
    if changed { revision = UUID() }
  }

  func cancel() {
    guard busy, !cancelRequested else { return }
    requestCancellation()
    revision = UUID()
  }

  func drain() async {
    await task?.value
    await management.drain()
  }

  func dismissForm(_ id: UUID) {
    guard formID == id else { return }
    formID = nil
    revision = UUID()
  }

  func discardChoices(presentationID: UUID) {
    guard presentation?.id == presentationID else { return }
    verified = nil
    formID = nil
    revision = UUID()
  }

  func notice(for presentationID: UUID) -> String? {
    guard let presentation, presentation.id == presentationID, presentation.current() else {
      return nil
    }
    guard let pending else { return lastNotice }
    guard pending.target == presentation.target else {
      return busy
        ? "A previous guest invitation request is finishing."
        : "Check a fresh inventory for this item before sending an invitation."
    }
    switch pending.outcome {
    case .checking: return "Sending the invitation…"
    case .cancelled:
      return "The request was cancelled. Refresh guest invitations before another send."
    case .uncertain: return GuestInvitationCreateError.outcomeUncertain.localizedDescription
    case .failed(let message): return message + " Refresh guest invitations before another send."
    case .acknowledged:
      return
        "The server acknowledged the invitation. Its record must be confirmed in a fresh inventory before another send."
    }
  }

  func needsRefresh(for presentationID: UUID) -> Bool {
    presentation?.id == presentationID && pending != nil
  }

  func observed(_ read: GuestInventoryObservation, presentationID: UUID) {
    guard !busy else { return }
    reconcile(read, presentationID: presentationID)
  }

  func canInvite(presentationID: UUID, readID: UUID?) -> Bool {
    guard let presentation, presentation.id == presentationID, presentation.current(),
      !busy, pending == nil, let verified, verified.id == readID,
      verified.mutationBoundary == inventoryBoundary, !verified.listing.roles.isEmpty
    else { return false }
    return true
  }

  func openForm(presentationID: UUID, readID: UUID?) -> GuestInvitationFormContext? {
    guard formID == nil, canInvite(presentationID: presentationID, readID: readID),
      let presentation, presentation.id == presentationID, let verified
    else { return nil }
    let form = GuestInvitationFormContext(
      source: presentation.source, readID: verified.id,
      mutationBoundary: inventoryBoundary, roles: verified.listing.roles)
    formID = form.id
    return form
  }

  func formIsCurrent(_ form: GuestInvitationFormContext) -> Bool {
    formID == form.id && presentation?.id == form.source.sharing.id
      && canInvite(presentationID: form.source.sharing.id, readID: form.readID)
      && form.mutationBoundary == inventoryBoundary
  }

  @discardableResult
  func send(
    _ draft: GuestInvitationCreateDraft, form: GuestInvitationFormContext,
    using services: GuestInvitationCreateServices
  ) -> Task<Void, Never>? {
    guard formIsCurrent(form), services.current(), services.canBegin(), !Task.isCancelled,
      services.context.sharing.id == form.source.sharing.id,
      form.roles.contains(where: { $0.id.utf8.elementsEqual(draft.roleID.utf8) }),
      (try? draft.validate()) != nil
    else { return nil }
    guard services.current(), formIsCurrent(form), !Task.isCancelled else { return nil }
    let ticket = UUID()
    running = ticket
    owner = form.source.sharing.id
    settled = false
    cancelRequested = false
    formID = nil
    verified = nil
    lastNotice = nil
    pending = Pending(target: GuestInvitationTarget(form.source), outcome: .checking)
    let work = Task { [weak self] in
      guard let self else { return }
      await self.run(ticket: ticket, draft: draft, form: form, services: services)
    }
    task = work
    revision = UUID()
    return work
  }

  private func run(
    ticket: UUID, draft: GuestInvitationCreateDraft, form: GuestInvitationFormContext,
    services: GuestInvitationCreateServices
  ) async {
    defer { finish(ticket) }
    guard !Task.isCancelled, services.current(), services.canBegin() else {
      pending?.outcome = .cancelled
      return
    }
    guard !Task.isCancelled, running == ticket else { return }
    do {
      let receipt = try await services.create(draft)
      markSettled(ticket)
      guard form.source.accepts(receipt, draft: draft),
        let match = GuestInvitationReceiptMatch(receipt)
      else {
        throw GuestInvitationCreateError.outcomeUncertain
      }
      pending?.outcome = .acknowledged(match)
      revision = UUID()
      guard !Task.isCancelled, presentation?.id == owner, services.current() else { return }
      if let read = await services.refresh(inventoryBoundary), running == ticket,
        !Task.isCancelled, services.current(), presentation?.id == owner
      {
        reconcile(read, presentationID: form.source.sharing.id)
      }
    } catch {
      markSettled(ticket)
      if let late = error as? GuestInvitationLateAcknowledgement,
        late.target == GuestInvitationTarget(form.source)
      {
        pending?.outcome = .acknowledged(late.receipt)
      } else if (error as? GuestInvitationCreateError) == .outcomeUncertain {
        pending?.outcome = .uncertain
      } else if error is CancellationError || Task.isCancelled {
        pending?.outcome = .cancelled
      } else {
        pending?.outcome = .failed(Self.message(error))
      }
      revision = UUID()
    }
  }

  private func reconcile(_ read: GuestInventoryObservation, presentationID: UUID) {
    guard let presentation, presentation.id == presentationID, presentation.current(),
      read.mutationBoundary == inventoryBoundary, presentation.source.accepts(read.listing)
    else { return }
    if let pending, pending.target == presentation.target {
      if case .acknowledged(let match) = pending.outcome {
        guard match.matches(read.listing) else {
          verified = nil
          revision = UUID()
          return
        }
        lastNotice = "The invitation record is confirmed. Email delivery is not confirmed here."
      } else if case .uncertain = pending.outcome {
        lastNotice =
          "Inventory refreshed. The earlier invitation remains unconfirmed. Review these records before another invitation."
      } else {
        lastNotice = nil
      }
    } else {
      lastNotice = nil
    }
    // A different target retires the previous receipt only after its own fresh inventory.
    pending = nil
    verified = read
    formID = nil
    revision = UUID()
  }

  private func requestCancellation() {
    cancelRequested = true
    task?.cancel()
    if let pending, case .checking = pending.outcome { self.pending?.outcome = .cancelled }
  }
  private func markSettled(_ ticket: UUID) {
    guard running == ticket, !settled else { return }
    settled = true
    inventoryBoundary = UUID()
  }
  private func finish(_ ticket: UUID) {
    guard running == ticket else { return }
    markSettled(ticket)
    task = nil
    running = nil
    owner = nil
    // Private authority is complete before the last, reentrant publication.
    revision = UUID()
  }
  private static func message(_ error: Error) -> String {
    if let error = error as? GuestInvitationCreateError { return error.localizedDescription }
    if let error = error as? AccountGuestPermissionsError { return error.localizedDescription }
    if let error = error as? CloudError { return error.localizedDescription }
    return "The invitation request could not finish. Check the account and connection."
  }
}
