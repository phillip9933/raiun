import CoreGraphics
import RaiunCore

extension AppStore {
  func loadCloudVideoPoster(for target: FileActionsTarget, scene: AppLockSceneState.ID?)
    async throws
    -> CGImage?
  {
    guard !isUITest, !Task.isCancelled, target.isCurrent(in: self),
      CloudVideoPosterRangeSource.supports(target.item),
      let scene, let revision = appLock.ownerSceneRevision(scene)
    else { return nil }
    let admission = try appLock.captureAdmission()
    let requireCurrent: @Sendable () async throws -> Void = {
      try Task.checkCancellation()
      try await MainActor.run {
        try self.appLock.require(admission)
        guard self.appLock.ownerSceneRevision(scene) == revision, target.isCurrent(in: self) else {
          throw CancellationError()
        }
      }
      try Task.checkCancellation()
    }
    return try await loadCloudVideoPoster(for: target, requireCurrent: requireCurrent)
  }

  /// Files checks its live directory. Gallery checks its own reauthorized page and scene.
  func loadCloudVideoPoster(
    for target: FileActionsTarget, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> CGImage? {
    guard !isUITest, CloudVideoPosterRangeSource.supports(target.item) else { return nil }
    try await requireCurrent()
    let saved = target.session.account
    let account = makeClient(saved).account
    let credential = try await credential(saved)
    try await requireCurrent()
    let image = try await network {
      try await withThrowingTaskGroup(of: CGImage?.self) { group in
        group.addTask {
          let source = try await CloudVideoPosterRangeSource.prepare(
            account: account, item: target.item, space: target.space, credential: credential,
            requireCurrent: requireCurrent)
          return try await CloudVideoPosterAccess.render(source)
        }
        group.addTask {
          try await Task.sleep(for: .seconds(10))
          throw SavedVideoPosterError.generationTimedOut
        }
        defer { group.cancelAll() }
        guard let image = try await group.next() else {
          throw SavedVideoPosterError.generationTimedOut
        }
        return image
      }
    }
    try await requireCurrent()
    return image
  }
}

enum CloudVideoPosterAccess {
  static func render(_ source: CloudVideoPosterRangeSource) async throws -> CGImage? {
    let header = try await source.read(offset: 0, count: 12)
    guard source.container.acceptsHeader(header, length: source.length) else { return nil }
    let poster = try await VideoPosterRenderer.render(
      source: .cloud(source), permit: SavedVideoPosterReadPermit())
    return poster?.image
  }
}
