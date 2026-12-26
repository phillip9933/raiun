#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore

  /// A saved preference cannot open a vault. A run belongs to one live presentation.
  struct VaultCameraAutomation: Sendable {
    enum Status: Equatable {
      case idle, checking, uploading
      case waiting(Int)
      case needsReview, paused
    }

    private(set) var status = Status.idle
    private(set) var runID: UUID?
    private(set) var consentID: UUID?
    private(set) var route: [EncryptedDirectory] = []

    mutating func start(_ consent: UUID) -> UUID? {
      guard runID == nil, status == .idle else { return nil }
      let id = UUID()
      runID = id
      consentID = consent
      status = .checking
      return id
    }

    mutating func bind(_ resolved: [EncryptedDirectory], run: UUID) throws {
      guard runID == run, route.isEmpty, resolved.count >= 2 else { throw CancellationError() }
      route = resolved
    }

    func admits(_ setup: EncryptedCameraBackupPlan.Setup?, active: Bool, protected: Bool) -> Bool {
      guard active, protected, let consentID, runID != nil, !route.isEmpty,
        let schedule = setup?.schedule
      else { return false }
      return schedule.consentID == consentID
    }

    mutating func update(_ next: Status, run: UUID) {
      guard runID == run else { return }
      status = next
    }

    mutating func end(_ run: UUID, status result: Status) {
      guard runID == run else { return }
      runID = nil
      route.removeAll()
      status = result
    }
  }
#endif
