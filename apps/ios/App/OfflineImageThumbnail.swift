import Foundation
import RaiunCore
import SwiftUI

/// Authority for an exact committed Offline thumbnail, independent of Files navigation.
struct OfflineImageThumbnailAccess {
  let record: OfflineRecord
  private let session: AccountSearchContext
  private let scene: AppLockSceneState.ID
  private let revision: UUID
  private let admission: AppLockController.Admission

  @MainActor
  init?(record: OfflineRecord, scene: AppLockSceneState.ID?, store: AppStore) {
    guard !store.isUITest, let scene, let revision = store.appLock.ownerSceneRevision(scene),
      let session = store.searchContext(), let admission = try? store.appLock.captureAdmission(),
      Self.isCandidate(record),
      record.accountID.utf8.elementsEqual(session.account.id.utf8),
      store.recentsAccountMatchesSelected(session.account),
      store.library.isAccountAdmitted(record.accountID), store.library.offline.contains(record)
    else { return nil }
    let account = CloudAccount(
      id: session.account.id, server: session.account.server,
      displayName: session.account.displayName)
    guard
      (try? RecentFilesStore.validatePresentationMetadata(account: account, record: record)) != nil
    else { return nil }
    self.record = record
    self.session = session
    self.scene = scene
    self.revision = revision
    self.admission = admission
  }

  var key: BrowserThumbnailKey {
    BrowserThumbnailKey(offline: record, session: session, ownerRevision: revision)
  }

  @MainActor
  func isCurrent(in store: AppStore, records: [OfflineRecord]) -> Bool {
    !store.isUITest && store.searchContextIsCurrent(session)
      && store.recentsAccountMatchesSelected(session.account)
      && store.appLock.accepts(admission) && store.appLock.ownerSceneRevision(scene) == revision
      && store.library.isAccountAdmitted(record.accountID) && records.contains(record)
  }

  @MainActor
  func bytes(in store: AppStore) async throws -> Data? {
    guard Self.isStillImageCandidate(record) else { return nil }
    return try await SavedPhotoDetailsAccess.thumbnailBytes(for: record, in: store) {
      isCurrent(in: store, records: store.library.offline)
    }
  }

  @MainActor
  func poster(in store: AppStore) async throws -> SavedVideoPoster? {
    try await SavedVideoPosterAccess.poster(for: record, in: store) {
      isCurrent(in: store, records: store.library.offline)
    }
  }

  static func isCandidate(_ record: OfflineRecord) -> Bool {
    isStillImageCandidate(record) || SavedVideoPosterAccess.isCandidate(record.item)
  }

  private static func isStillImageCandidate(_ record: OfflineRecord) -> Bool {
    guard !record.item.isFolder, !record.item.isEncryptedBoundary,
      let size = record.item.size, size > 0, size <= Int64(FileThumbnailClient.maximumBytes)
    else { return false }
    // The catalog does not persist DAV MIME hints. ImageIO checks the actual format after opening.
    let suffix = (record.item.name as NSString).pathExtension.lowercased()
    return suffix == "jpg" || suffix == "jpeg" || suffix == "png"
  }
}

struct OfflineImageThumbnailSource {
  let record: OfflineRecord
  let thumbnails: BrowserThumbnails
}

struct OfflineImageThumbnail<Glyph: View>: View {
  let record: OfflineRecord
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
  }

  var body: some View {
    let access =
      scenePhase == .active
      ? OfflineImageThumbnailAccess(record: record, scene: sceneID, store: store) : nil
    let request = access.flatMap { access in
      access.isCurrent(in: store, records: library.offline)
        ? Request(key: access.key, revision: thumbnails.revision) : nil
    }
    Group {
      if let request, let thumbnail = thumbnails.images[request.key] {
        Image(uiImage: UIImage(cgImage: thumbnail))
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
      guard let request, let access else { return }
      await thumbnails.load(
        request.key,
        current: {
          scenePhase == .active && access.isCurrent(in: store, records: library.offline)
        },
        readSavedVideoPoster: { try await access.poster(in: store) },
        readSaved: { try await access.bytes(in: store) },
        read: { nil })
    }
  }
}
