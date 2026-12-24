import RaiunCore
import SwiftUI

struct BrowserThumbnailKey: Hashable, Sendable {
  let generation: UUID
  let identity: [Data?]
  let savedRecordID: String?

  init(_ target: FileActionsTarget, savedRecordID: String? = nil) {
    self.savedRecordID = savedRecordID
    generation = target.session.generation
    let values: [String?] = [
      target.session.account.id, target.session.account.server.absoluteString,
      target.space.id, target.space.rootItemID, target.space.davRoot.absoluteString,
      target.folder?.absoluteString, target.item.id, target.item.url.absoluteString,
      target.item.name, target.item.etag, target.item.permissions,
      target.item.size.map(String.init),
      target.item.modifiedAt.map { String($0.timeIntervalSinceReferenceDate.bitPattern) },
    ]
    identity = values.map { $0.map { Data($0.utf8) } }
  }

  init(offline record: OfflineRecord, session: AccountSearchContext, ownerRevision: UUID) {
    generation = session.generation
    savedRecordID = record.id
    let values: [String?] = [
      session.account.id, session.account.server.absoluteString, ownerRevision.uuidString,
      record.spaceID, record.item.id, record.item.url.absoluteString, record.item.etag,
      record.item.size.map(String.init),
    ]
    identity = values.map { $0.map { Data($0.utf8) } }
  }
}

@MainActor
final class BrowserThumbnails: ObservableObject {
  @Published private(set) var images: [BrowserThumbnailKey: CGImage] = [:]
  private(set) var videoDurations: [BrowserThumbnailKey: Int] = [:]
  @Published private(set) var revision = UUID()
  private var orderedKeys: [BrowserThumbnailKey] = []
  private var active: [BrowserThumbnailKey: UUID] = [:]
  private struct Waiting {
    let key: BrowserThumbnailKey
    let id: UUID
    let continuation: CheckedContinuation<Bool, Never>
  }
  private var waiting: [Waiting] = []

  func invalidate() {
    let cancelled = waiting
    waiting.removeAll()
    videoDurations.removeAll()
    images.removeAll()
    orderedKeys.removeAll()
    revision = UUID()
    for wait in cancelled { wait.continuation.resume(returning: false) }
  }

  func load(
    _ key: BrowserThumbnailKey, current: @MainActor () -> Bool,
    readSavedVideoPoster: @MainActor () async throws -> SavedVideoPoster? = { nil },
    readSaved: @MainActor () async throws -> Data? = { nil },
    readCloudVideoPoster: @MainActor () async throws -> CGImage? = { nil },
    read: @MainActor () async throws -> Data?
  ) async {
    guard current(), images[key] == nil else { return }
    let expected = revision
    let id = UUID()
    guard await acquire(key, id: id) else { return }
    defer { release(key, id: id) }
    guard !Task.isCancelled, revision == expected, current(), images[key] == nil else { return }
    do {
      let poster = try? await readSavedVideoPoster()
      var thumbnail = poster?.image
      guard !Task.isCancelled, revision == expected, current() else { return }
      if thumbnail == nil {
        let saved = try? await readSaved()
        guard !Task.isCancelled, revision == expected, current() else { return }
        if let saved {
          thumbnail = await decode(saved, source: .saved)
          guard !Task.isCancelled, revision == expected, current() else { return }
        }
      }
      if thumbnail == nil {
        let data = try await read()
        guard !Task.isCancelled, revision == expected, current() else { return }
        if let data {
          thumbnail = await decode(data, source: .server)
        } else {
          thumbnail = try await readCloudVideoPoster()
        }
      }
      guard let thumbnail, !Task.isCancelled, revision == expected, current() else { return }
      if orderedKeys.count == 16 {
        let oldest = orderedKeys.removeFirst()
        videoDurations[oldest] = nil
        images[oldest] = nil
      }
      orderedKeys.append(key)
      videoDurations[key] = poster?.duration
      images[key] = thumbnail
    } catch {
      // An unavailable server thumbnail leaves the existing file glyph visible.
    }
  }

  private enum Source: Sendable { case saved, server }

  /// The same three read slots also bound off-main ImageIO work. Keep the stricter
  /// server pixel limit independent of the saved-photo downsampling policy.
  private func decode(_ data: Data, source: Source) async -> CGImage? {
    let work = Task.detached(priority: .utility) { () -> CGImage? in
      guard !Task.isCancelled else { return nil }
      switch source {
      case .saved: return FileThumbnailImage.decodeSharedStillImage(data)
      case .server: return FileThumbnailImage.decode(data)
      }
    }
    return await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
  }

  private func acquire(_ key: BrowserThumbnailKey, id: UUID) async -> Bool {
    guard !Task.isCancelled else { return false }
    if active.count < 3, active[key] == nil {
      active[key] = id
      return true
    }
    guard waiting.count < 24 else { return false }
    // A new layout can request this item before the previous view's task unwinds.
    // Queue it until that task releases the key, then recheck the cache.
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled {
          continuation.resume(returning: false)
        } else {
          waiting.append(Waiting(key: key, id: id, continuation: continuation))
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.cancelWaiting(id) }
    }
  }

  private func release(_ key: BrowserThumbnailKey, id: UUID) {
    guard active[key] == id else { return }
    active[key] = nil
    guard let index = waiting.firstIndex(where: { active[$0.key] == nil }) else { return }
    let next = waiting.remove(at: index)
    active[next.key] = next.id
    next.continuation.resume(returning: true)
  }

  private func cancelWaiting(_ id: UUID) {
    guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
    waiting.remove(at: index).continuation.resume(returning: false)
  }
}

struct BrowserMediaThumbnail<Glyph: View>: View {
  let item: CloudItem
  @ObservedObject var thumbnails: BrowserThumbnails
  let width: CGFloat
  let height: CGFloat
  @ViewBuilder let glyph: () -> Glyph
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID

  private struct Request: Hashable {
    let key: BrowserThumbnailKey
    let revision: UUID
    let connection: UUID
  }

  var body: some View {
    let target = scenePhase == .active ? store.thumbnailTarget(for: item) : nil
    let saved = target.flatMap {
      SavedPhotoDetailsAccess(
        item: $0.item, scene: sceneID, store: store, maximumBytes: FileThumbnailClient.maximumBytes,
        records: library.offline)
    }
    let savedVideo = target.flatMap {
      SavedVideoPosterAccess(item: $0.item, scene: sceneID, store: store, records: library.offline)
    }
    let key = target.map {
      BrowserThumbnailKey($0, savedRecordID: saved?.record.id ?? savedVideo?.record.id)
    }
    let request = key.map {
      Request(key: $0, revision: thumbnails.revision, connection: store.browsingConnectionRevision)
    }
    Group {
      if let key, let preview = thumbnails.images[key] {
        Image(uiImage: UIImage(cgImage: preview))
          .resizable()
          .scaledToFill()
          .frame(width: width, height: height)
          .clipShape(.rect(cornerRadius: 4))
      } else {
        glyph()
      }
    }
    .accessibilityHidden(true)
    .task(id: request) {
      guard let key, let target, let request else { return }
      await thumbnails.load(
        key,
        current: {
          scenePhase == .active && target.isCurrent(in: store)
            && store.browsingConnectionRevision == request.connection
            && (saved?.isCurrent(in: store, records: library.offline) ?? true)
            && (savedVideo?.isCurrent(in: store, records: library.offline) ?? true)
        },
        readSavedVideoPoster: { try await savedVideo?.poster(in: store) },
        readSaved: { try await saved?.thumbnailBytes(in: store) },
        readCloudVideoPoster: {
          guard savedVideo == nil else { return nil }
          return try await store.loadCloudVideoPoster(for: target, scene: sceneID)
        },
        read: { try await store.loadThumbnail(for: target, scene: sceneID) })
    }
  }
}

extension AppStore {
  func thumbnailTarget(for item: CloudItem) -> FileActionsTarget? {
    guard !isUITest, FileThumbnailClient.supports(item), let session = searchContext(),
      let space = selectedSpace
    else { return nil }
    let target = FileActionsTarget(session: session, space: space, folder: folder, item: item)
    return target.isCurrent(in: self) ? target : nil
  }

  func loadThumbnail(for target: FileActionsTarget, scene: AppLockSceneState.ID?) async throws
    -> Data?
  {
    guard !isUITest, !Task.isCancelled, target.isCurrent(in: self), let scene,
      let revision = appLock.ownerSceneRevision(scene)
    else {
      throw CancellationError()
    }
    let saved = target.session.account
    let admission = try appLock.captureAdmission()
    let check: @MainActor @Sendable () throws -> Void = {
      guard self.appLock.ownerSceneRevision(scene) == revision, target.isCurrent(in: self) else {
        throw CancellationError()
      }
    }
    let (item, space) = (target.item, target.space)
    let transport = try browsingTransport(saved, admission: admission, requireCurrent: check)
      .forThumbnail(for: item, in: space)
    let client = FileThumbnailClient(account: makeClient(saved).account, transport: transport)
    let credential = try await credential(saved)
    try check()
    let data = try await network {
      try await client.preview(for: item, in: space, credential: credential) {
        try await check()
      }
    }
    try Task.checkCancellation()
    try check()
    return data
  }
}
