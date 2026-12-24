import Foundation
import RaiunCore

/// Only inspect existing private downloads. The resulting order grants no
/// permission to display a row, request a preview or open the original.
enum GalleryCaptureDates {
  private struct Candidate: Sendable {
    let photo: GalleryListingPhoto
    let record: OfflineRecord
  }

  static func update(
    _ order: GalleryOrder, photos: [GalleryListingPhoto], offline: [OfflineRecord],
    accountID: String, root: URL, zone: TimeZone,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> GalleryOrder {
    try await requireCurrent()
    var result = order
    result.retain(photos)
    let records = Dictionary(
      grouping: offline.filter { $0.accountID.utf8.elementsEqual(accountID.utf8) },
      by: { [Data($0.spaceID.utf8), Data($0.item.id.utf8)] })
    var candidates: [Candidate] = []
    for photo in photos where result.needsDate(photo) {
      try Task.checkCancellation()
      result.record(nil, for: photo)
      let key = [Data(photo.space.id.utf8), Data(photo.item.id.utf8)]
      guard
        let matches = records[key]?.filter({
          FileVersionsContext.sameSource($0.item, photo.item)
        }), matches.count == 1, let record = matches.first,
        // OfflineRecord intentionally drops MIME hints. Only the current listing
        // classifies media. The decoder still checks the admitted local bytes.
        FolderPhotoTimelineDay.isJPEG(photo.item)
          || (photo.item.listedFileType == .video && SavedVideoPosterAccess.isCandidate(photo.item))
      else { continue }
      candidates.append(Candidate(photo: photo, record: record))
    }
    guard !candidates.isEmpty else { return result }
    try await requireCurrent()
    let files = try? OfflineCatalog(root: root).inspectionURLs(
      for: candidates.map(\.record), accountID: accountID)
    for candidate in candidates {
      try await requireCurrent()
      let record = candidate.record
      guard let file = files?[record.id], let size = record.item.size else { continue }
      let day: Date?
      if candidate.photo.item.listedFileType == .video {
        guard let container = SavedVideoPosterAccess.container(for: record.item.name),
          let descriptor = try? SavedVideoDescriptor.open(
            file, expectedLength: size, container: container),
          let date = try? await VideoPosterRenderer.creationDate(
            file: descriptor, container: container, timeout: .seconds(1))
        else { continue }
        day = GalleryDay.videoDate(date, in: zone)
      } else {
        guard
          let data = try? SavedPhotoDetailsAccess.readBytes(
            file, expectedLength: size, maximumBytes: SavedPhotoDetailsMetadata.maximumBytes),
          data.starts(with: [0xff, 0xd8, 0xff]),
          let metadata = SavedPhotoDetailsMetadata.read(from: data),
          let date = metadata.cameraDate
        else { continue }
        day = GalleryDay.cameraDate(date, in: zone)
      }
      try await requireCurrent()
      result.record(day, for: candidate.photo)
    }
    try await requireCurrent()
    return result
  }
}
