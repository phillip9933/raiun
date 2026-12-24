import Combine
import Foundation

/// Owned by a single backup screen. No account-wide transfer cancellation.
@MainActor
final class BackupConflictDecision: ObservableObject {
  struct Request: Identifiable {
    let id: UUID
    let name: String
  }

  @Published private(set) var request: Request?
  private var response: CheckedContinuation<Bool, Never>?

  func askToSkip(_ name: String) async throws {
    try Task.checkCancellation()
    guard request == nil else { throw CancellationError() }
    let id = UUID()
    let skip = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        response = continuation
        request = Request(id: id, name: name)
      }
    } onCancel: {
      Task { @MainActor in self.resolve(id, skip: false) }
    }
    guard skip else { throw CancellationError() }
    try Task.checkCancellation()
  }

  func resolve(_ id: UUID, skip: Bool) {
    guard request?.id == id, let response else { return }
    self.response = nil
    request = nil
    response.resume(returning: skip)
  }

  func dismiss() {
    if let request { resolve(request.id, skip: false) }
  }
}
