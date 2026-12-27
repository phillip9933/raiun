import Foundation
import RaiunCore
import UIKit

/// This one foreground presentation owns anonymous Forms requests separately from account traffic.
@MainActor
final class PublicFormResponseSession: Identifiable {
  struct Link {
    let origin: URL
    fileprivate let value: PublicFormLink
    fileprivate let owner: UUID
  }

  let id = UUID()
  private weak var store: AppStore?
  private let context: AccountSearchContext
  private let scene: AppLockSceneState.ID
  private let revision: UUID
  private let connection: UUID
  private let signIn: UUID
  private let admission: AppLockController.Admission
  private let client: PublicFormsClient
  private var open = true
  private var attempted = false

  init(store: AppStore, context: AccountSearchContext, scene: AppLockSceneState.ID) throws {
    guard let revision = store.appLock.ownerSceneRevision(scene) else {
      throw CancellationError()
    }
    self.store = store
    self.context = context
    self.scene = scene
    self.revision = revision
    connection = store.browsingConnectionRevision
    signIn = store.browserSignInRevision
    admission = try store.appLock.captureAdmission()
    client = PublicFormsClient(disallowsCellular: store.browsingDisallowsCellular)
    try requireCurrent()
  }

  var isCurrent: Bool {
    guard open, let store else { return false }
    return store.serverConnectionIsCurrent(context, in: scene)
      && store.appLock.accepts(admission)
      && store.appLock.ownerSceneRevision(scene) == revision
      && store.browsingConnectionRevision == connection && store.browserSignInRevision == signIn
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
  }

  func invalidate() { open = false }

  func link(from text: String) throws -> Link {
    try requireCurrent()
    let link = try PublicFormLink(pasted: text, accountServer: context.account.server)
    return Link(origin: link.origin, value: link, owner: id)
  }

  func load(_ link: Link) async throws -> PublicForm {
    try requireCurrent()
    guard let store, link.owner == id else { throw CancellationError() }
    let source = link.value
    let form = try await store.network { [client] in
      try await client.load(source, requireCurrent: { try await self.requireCurrent() })
    }
    try requireCurrent()
    return form
  }

  func submit(
    _ answers: [String: PublicFormAnswer], for form: PublicForm, at link: Link
  ) async throws -> PublicFormSubmission {
    try requireCurrent()
    guard !attempted, let store, link.owner == id else { throw CancellationError() }
    attempted = true
    let source = link.value
    let result = try await store.networkMutation(
      { [client] in
        try await client.submit(
          answers, for: form, at: source, requireCurrent: { try await self.requireCurrent() })
      }, onRetired: { _ in PublicFormsError.uncertain })
    do { try requireCurrent() } catch { throw PublicFormsError.uncertain }
    return result
  }

  private func requireCurrent() throws {
    try Task.checkCancellation()
    guard isCurrent else { throw CancellationError() }
  }
}
