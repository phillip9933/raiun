import Foundation
import RaiunCore

extension AppStore {
  func serverDocumentAppsTarget(for item: CloudItem) -> FileActionsTarget? {
    guard let session = searchContext(), let space = selectedSpace else { return nil }
    let target = FileActionsTarget(session: session, space: space, folder: folder, item: item)
    return serverDocumentAppsTargetIsCurrent(target) ? target : nil
  }

  func serverDocumentAppsTargetIsCurrent(_ target: FileActionsTarget) -> Bool {
    !isUITest && FileVersionsContext.ordinaryVersion(target.item) && target.isCurrent(in: self)
  }

  func serverDocumentChoices(
    _ target: FileActionsTarget, active: @MainActor () -> Bool
  ) async throws -> ServerDocumentAppCatalog {
    let client = documentAppsClient(target)
    let (item, space) = (target.item, target.space)
    return try await admittedDocumentAppOperation(target, active: active) {
      try await client.list(for: item, in: space, credential: $0)
    }
  }

  func serverDocumentBrowserURL(
    _ choice: ServerDocumentApp, catalog: ServerDocumentAppCatalog, target: FileActionsTarget,
    active: @MainActor () -> Bool
  ) async throws -> URL {
    let saved = target.session.account
    guard catalog.accountID.utf8.elementsEqual(saved.id.utf8),
      catalog.server.absoluteString.utf8.elementsEqual(saved.server.absoluteString.utf8),
      FileVersionsContext.sameSpace(catalog.space, target.space), target.matches(catalog.item)
    else { throw ServerDocumentAppError.staleSelection }
    let client = documentAppsClient(target)
    return try await admittedDocumentAppOperation(target, active: active) {
      try await client.prepareBrowserOpen(choice, from: catalog, credential: $0)
    }
  }

  private func documentAppsClient(_ target: FileActionsTarget) -> ServerDocumentAppsClient {
    let saved = target.session.account
    return ServerDocumentAppsClient(
      account: CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName))
  }

  private func admittedDocumentAppOperation<Value: Sendable>(
    _ target: FileActionsTarget, active: @MainActor () -> Bool,
    operation: @escaping @Sendable (AccessCredential) async throws -> Value
  ) async throws -> Value {
    try requireDocumentAppTarget(target, active: active)
    let authorization = try await credential(target.session.account)
    try requireDocumentAppTarget(target, active: active)
    let result = try await network { try await operation(authorization) }
    try requireDocumentAppTarget(target, active: active)
    return result
  }

  private func requireDocumentAppTarget(
    _ target: FileActionsTarget, active: @MainActor () -> Bool
  ) throws {
    try Task.checkCancellation()
    guard active(), serverDocumentAppsTargetIsCurrent(target) else {
      throw ServerDocumentAppError.staleSelection
    }
  }
}
