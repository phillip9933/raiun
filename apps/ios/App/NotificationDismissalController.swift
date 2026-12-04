import Combine
import CryptoKit
import Foundation
import RaiunCore

/// One actual mutation lifetime across sheet dismissal; display metadata stays presentation-scoped.
@MainActor
final class NotificationDismissalController: ObservableObject {
  static let maximumReceipts = 16
  struct Confirmation: Identifiable {
    let id = UUID()
    let record: ServerNotification
  }
  private struct Target: Equatable {
    let digest: Data
    init(_ context: AccountSearchContext) {
      var framed = Data()
      for value in [
        context.account.id, context.account.server.absoluteString, context.account.username,
      ] {
        let bytes = Data(value.utf8)
        framed.append(contentsOf: "\(bytes.count):".utf8)
        framed.append(bytes)
      }
      digest = Data(SHA256.hash(data: framed))
    }
  }
  private enum Outcome { case running, acknowledged, uncertain, notDispatched }
  private struct Pending {
    let idDigest: Data
    var outcome: Outcome
  }
  private struct Presentation {
    let id: UUID
    let services: NotificationDismissalServices
    var target: Target { Target(services.context) }
  }
  @Published private var revision = UUID()
  private var presentation: Presentation?
  private var records: [ServerNotification]?
  private var selected: Confirmation?
  private var observation: AnyCancellable?
  private var receipts: [Data: Pending] = [:]
  private var task: Task<Void, Never>?
  private var owner: UUID?
  private var running: UUID?
  private var cancelRequested = false
  private var lastNotice: String?
  private(set) var inventoryBoundary = UUID()

  var busy: Bool { task != nil }
  func confirmation(id: UUID) -> Confirmation? {
    guard presentation?.id == id, presentation?.services.current() == true,
      presentation?.id == id
    else { return nil }
    return selected
  }

  func present(id: UUID, using services: NotificationDismissalServices) {
    guard services.current() else {
      close(id: id)
      return
    }
    guard presentation?.id != id else { return }
    if busy && !cancelRequested { cancelTask() }
    presentation = Presentation(id: id, services: services)
    records = nil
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
      records = nil
      selected = nil
      lastNotice = nil
      observation?.cancel()
      observation = nil
      changed = true
    }
    if owner == id && task != nil && !cancelRequested {
      cancelTask()
      changed = true
    }
    if changed { revision = UUID() }
  }

  func willRefresh(id: UUID) {
    guard presentation?.id == id else { return }
    records = nil
    selected = nil
    lastNotice = nil
    revision = UUID()
  }

  func observed(_ rows: [ServerNotification], id: UUID, boundary: UUID, reconcile: Bool = true) {
    guard !busy, boundary == inventoryBoundary, let presentation, presentation.id == id,
      presentation.services.current(), self.presentation?.id == id,
      rows.count <= 10_000, Set(rows.map(\.key)).count == rows.count
    else { return }
    records = rows
    selected = nil
    if reconcile, let pending = receipts[presentation.target.digest] {
      switch pending.outcome {
      case .notDispatched:
        receipts[presentation.target.digest] = nil
        lastNotice = "The earlier operation ended before dismissal. The inbox was checked again."
      case .acknowledged, .uncertain:
        if !rows.contains(where: { Data(SHA256.hash(data: $0.key)) == pending.idDigest }) {
          receipts[presentation.target.digest] = nil
          lastNotice = "The selected notification no longer appears in the latest inbox."
        } else {
          lastNotice =
            "The selected notification still appears in the latest inbox. No repeat request was sent."
        }
      case .running: break
      }
    }
    revision = UUID()
  }

  func canSelect(_ record: ServerNotification, id: UUID) -> Bool {
    guard !busy, let presentation, presentation.id == id,
      receipts[presentation.target.digest] == nil, receipts.count < Self.maximumReceipts,
      presentation.services.current(), self.presentation?.id == id, let records,
      records.contains(where: { $0.key == record.key }),
      (try? Self.validateID(record.id)) != nil
    else { return false }
    return true
  }

  func choose(_ record: ServerNotification, id: UUID) {
    guard selected == nil, canSelect(record, id: id),
      let fresh = records?.first(where: { $0.key == record.key })
    else { return }
    selected = Confirmation(record: fresh)
    revision = UUID()
  }

  func dismissConfirmation(id: UUID) {
    guard presentation?.id == id, selected != nil else { return }
    selected = nil
    revision = UUID()
  }

  @discardableResult
  func confirm(_ nonce: UUID, id: UUID) -> Task<Void, Never>? {
    guard let confirmation = selected, confirmation.id == nonce,
      canSelect(confirmation.record, id: id), let presentation, presentation.id == id,
      selected?.id == nonce
    else { return nil }
    let ticket = UUID()
    let recordID = confirmation.record.id
    selected = nil
    records = nil
    lastNotice = nil
    let target = presentation.target
    receipts[target.digest] = Pending(
      idDigest: Data(SHA256.hash(data: Data(recordID.utf8))), outcome: .running)
    owner = id
    running = ticket
    cancelRequested = false
    let work = Task { [weak self] in
      guard let self else { return }
      defer { self.finish(ticket) }
      do {
        try Task.checkCancellation()
        guard self.running == ticket, self.presentation?.id == id, presentation.services.current()
        else {
          throw CancellationError()
        }
        try Task.checkCancellation()
        try await presentation.services.dismiss(recordID)
        let stillCurrent = presentation.services.current()
        self.receipts[target.digest]?.outcome =
          Task.isCancelled || !stillCurrent
            || self.presentation?.id != id ? .uncertain : .acknowledged
      } catch {
        self.receipts[target.digest]?.outcome =
          (error as? ServerNotificationDismissalError) == .outcomeUncertain
          ? .uncertain : .notDispatched
      }
    }
    task = work
    revision = UUID()
    return work
  }

  func canCancel(id: UUID) -> Bool { busy && owner == id && !cancelRequested }

  func cancel(id: UUID) {
    guard canCancel(id: id) else { return }
    cancelTask()
    revision = UUID()
  }

  func drain() async { await task?.value }

  func sealPresentation() {
    if let id = presentation?.id { close(id: id) }
    if let owner { close(id: owner) }
  }

  func notice(id: UUID) -> String? {
    guard let presentation, presentation.id == id, presentation.services.current() else {
      return nil
    }
    if busy && owner != id { return "A previous notification request is finishing." }
    guard let pending = receipts[presentation.target.digest] else {
      return receipts.count >= Self.maximumReceipts
        ? "The saved reconciliation limit is full. Check earlier accounts' Notifications before another dismissal."
        : lastNotice
    }
    if busy {
      return cancelRequested
        ? "Cancellation requested. Waiting for the operation to finish…"
        : "Marking the selected notification as read…"
    }
    if let lastNotice { return lastNotice }
    switch pending.outcome {
    case .acknowledged:
      return "The server acknowledged dismissal. Refresh the inbox to check the result."
    case .uncertain:
      return
        "Dismissal may have completed. Refresh the inbox to reconcile it before another change."
    case .notDispatched:
      return "The operation ended before dismissal. Refresh the inbox before another change."
    case .running: return "Waiting for the operation to finish…"
    }
  }

  static func validateID(_ id: String) throws {
    guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, id.utf8.count <= 1_024,
      !id.utf8.elementsEqual("deprovision".utf8),
      !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw ServerNotificationDismissalError.invalidSelection }
  }

  private func cancelTask() {
    cancelRequested = true
    task?.cancel()
    selected = nil
    records = nil
  }

  private func finish(_ ticket: UUID) {
    guard running == ticket else { return }
    inventoryBoundary = UUID()
    task = nil
    owner = nil
    running = nil
    cancelRequested = false
    revision = UUID()
  }
}
