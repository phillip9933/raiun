import Foundation

@MainActor
enum TextFileDraftAutosave {
  static func write(
    request: UUID?, current: () -> UUID?, pause: () async throws -> Void, save: () throws -> Void
  ) async throws {
    guard let request, request == current() else { return }
    try await pause()
    try Task.checkCancellation()
    guard request == current() else { return }
    try save()
  }
}
