#if RAIUN_VAULT_LINKED
  import Foundation

  /// A short UIKit assertion for one reserved ciphertext PUT. This cannot
  /// authorize a request, read an original, unlock a vault or retry a write.
  @MainActor
  final class VaultCameraContinuation {
    private let runtime: ActiveTransferContinuation
    private var active: UUID?
    private var stop: (@MainActor () -> Void)?
    private var eligible: (@MainActor () -> Bool)?
    private var deadline: Task<Void, Never>?

    init(runtime: ActiveTransferContinuation = ActiveTransferContinuation()) {
      self.runtime = runtime
    }

    func begin(
      eligible: @escaping @MainActor () -> Bool,
      cancel: @escaping @MainActor () -> Void
    ) throws {
      guard active == nil, eligible() else { return }
      let id = UUID()
      try runtime.begin(id.uuidString) { [weak self] in
        if self?.active == id { self?.cancel() }
      }
      guard runtime.holdsAssertion(for: id.uuidString) else { return }
      active = id
      stop = cancel
      self.eligible = eligible
    }

    /// Retain only the current transport while the vault is being sealed.
    func leaveForeground() -> Bool {
      guard let id = active, eligible?() == true, deadline == nil else {
        cancel()
        return false
      }
      deadline = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(20)) } catch { return }
        if self?.active == id { self?.cancel() }
      }
      return true
    }

    func cancel() {
      let cancel = stop
      finish()
      cancel?()
    }

    func finish() {
      guard let id = active else { return }
      active = nil
      deadline?.cancel()
      deadline = nil
      eligible = nil
      stop = nil
      runtime.end(id.uuidString)
    }
  }
#endif
