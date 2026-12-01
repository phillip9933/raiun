import Foundation
import RaiunCore

extension AppStore {
  func upload(
    source: URL, name: String, destination: UploadDestination,
    sourceFinished: @escaping @MainActor () throws -> Void
  ) throws {
    let admission = try appLock.captureAdmission()
    guard contextGeneration == destination.generation,
      !isUITest, !loading, !recoveryRequired, !recoveryInProgress,
      accounts.contains(destination.account), selectedAccount == destination.account,
      spaces.contains(destination.space), selectedSpace == destination.space,
      folder == destination.folder
    else { throw UploadAdmissionError.destinationChanged }
    let client = makeClient(destination.account)
    let url = try client.childURL(
      name: name, parent: destination.folder ?? destination.space.davRoot,
      in: destination.space)
    let account = destination.account
    let identifier = library.upload(
      source: source, name: name, destination: url, space: destination.space, account: account,
      credential: { [weak self] in
        guard let self, self.appLock.accepts(admission),
          self.contextGeneration == destination.generation,
          !self.recoveryRequired, !self.recoveryInProgress,
          self.accounts.contains(account), self.selectedAccount == account
        else { throw CancellationError() }
        let credential = try await self.credential(account)
        try self.appLock.require(admission)
        guard self.contextGeneration == destination.generation else { throw CancellationError() }
        return credential
      },
      sourceFinished: sourceFinished)
    guard identifier != nil else { throw UploadAdmissionError.notQueued }
  }
}

private enum UploadAdmissionError: LocalizedError {
  case destinationChanged, notQueued

  var errorDescription: String? {
    switch self {
    case .destinationChanged: "This folder changed. Close Upload and choose the destination again."
    case .notQueued: "The upload could not start. Check available storage and unlock your device."
    }
  }
}
